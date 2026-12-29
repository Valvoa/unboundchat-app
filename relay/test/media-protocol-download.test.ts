// SPDX-License-Identifier: MIT
import { fixtureAppFetch, fixtureClientIp, fixtureRpcOutcome, fixtureRpcValue } from "./stock-fixture";
import {
  env,
  evictDurableObject,
  runDurableObjectAlarm,
  runInDurableObject,
  SELF,
} from "cloudflare:test";
import { describe, expect, it, vi } from "vitest";
import { qualifyMediaGateway, enrollGateway, hermesAuthToken } from "./helpers";
import { signRichInternalProof, hmacHex, legacyRichInternalProofMessage } from "../src/crypto";
import type { AppProtocolCapability } from "../src/app-protocol";
import type { MediaDispositionInput } from "../src/gateway-relay";
import { acceptedCapabilities, accept, baseAccept, AdmissionUploadTarget, heldUpload, admissionUploadInput, waitForHeldUpload, releaseHeldUpload, heldUploadPulls, admissionUploadState, byteStream, AppDownloadTarget, appDownloadTarget, AppMediaEvent, AckState, StoredAckReceipt, GatewayStub, savedDisposition, declinedDisposition, mediaAck, addAppMediaEvent, readAckState, requiredReceipt, writeAckReceipt, currentAlarm, heldMediaAck, TextAckTarget, textAckTarget, ackPath, httpAck, appDownload, internalAppDownload, installHeldAppMediaGet, installHeldAppMediaBody, releaseHeldAppMediaRead, waitForAppDownloadFlag, appDownloadInstanceNumber, mutateAppDownloadAuthority, observeBody, actualMediaBucket, stockGatewayHeaders, incrementInstanceNumber, expectRpcFailure, base64Url, hex } from './media-protocol-fixtures';

describe("private media HTTP protocol", () => {

  it("rejects every mismatched internal proof before an R2 read", async () => {
    const target = await appDownloadTarget();
    await runInDurableObject(target.gateway.stub, (instance) => {
      Reflect.set(instance, "testInvalidProofMediaGets", 0);
      const actual = actualMediaBucket();
      instance.testSetMediaBucket(new Proxy(actual, {
        get(bucket, property) {
          if (property === "get") {
            return (...args: Parameters<R2Bucket["get"]>) => {
              const calls = Reflect.get(instance, "testInvalidProofMediaGets");
              Reflect.set(
                instance,
                "testInvalidProofMediaGets",
                typeof calls === "number" ? calls + 1 : 1,
              );
              return Reflect.apply(bucket.get, bucket, args);
            };
          }
          const member = Reflect.get(bucket, property);
          return typeof member === "function" ? member.bind(bucket) : member;
        },
      }));
    });
    const cases = [
      { name: "proof", proof: "forged" },
      { name: "target", accountId: crypto.randomUUID() },
      { name: "profile", capabilityRevision: target.capabilityRevision + 1 },
      { name: "expiry", expiresAt: Math.floor(Date.now() / 1_000) - 1 },
      { name: "method", method: "POST" as const },
      { name: "media", mediaId: crypto.randomUUID() },
      { name: "event", eventId: crypto.randomUUID() },
      { name: "query", query: "?forged=1" },
    ];
    for (const testCase of cases) {
      const response = await internalAppDownload(target, testCase);
      expect(response.status, testCase.name).toBe(
        testCase.name === "proof" || testCase.name === "expiry" ? 503 : testCase.name === "profile" ? 409 : 404);
      if (testCase.name === "proof" || testCase.name === "expiry") {
        expect(response.headers.get("retry-after")).toBe("1");
        expect(await response.json()).toEqual({error: "temporarily_unavailable"});
      }
    }
    expect(await runInDurableObject(target.gateway.stub, (instance) =>
      Reflect.get(instance, "testInvalidProofMediaGets"))).toBe(0);
  });

  it.each(["missing", "malformed"] as const)(
    "keeps %s media proof configuration retryable without storage reads",
    async (mode) => {
      const target = await appDownloadTarget();
      const before = await readAckState(target);
      await runInDurableObject(target.gateway.stub, async (instance) => {
        const bindings = Reflect.get(instance, "env");
        const original = bindings.RELAY_INTERNAL_PROOF_KEYS;
        const bucket = actualMediaBucket();
        let gets = 0;
        instance.testSetMediaBucket(
          new Proxy(bucket, {
            get(target, property) {
              if (property === "get") {
                return (...args: Parameters<R2Bucket["get"]>) => {
                  gets++;
                  return Reflect.apply(target.get, target, args);
                };
              }
              const value = Reflect.get(target, property);
              return typeof value === "function" ? value.bind(target) : value;
            },
          }),
        );
        try {
          const response = await internalAppDownload(
            target,
            {},
            async (request) => {
              bindings.RELAY_INTERNAL_PROOF_KEYS = mode === "missing"
                ? undefined
                : "not-json";
              return instance.fetch(request);
            },
          );
          expect(response.status).toBe(503);
          expect(response.headers.get("retry-after")).toBe("1");
          expect(await response.json()).toEqual({
            error: "temporarily_unavailable",
          });
          expect(gets).toBe(0);
        } finally {
          bindings.RELAY_INTERNAL_PROOF_KEYS = original;
          instance.testSetMediaBucket(bucket);
        }
      });
      expect(await readAckState(target)).toEqual(before);
    },
  );

  it("keeps a legacy media proof expiring during HMAC retryable without plaintext or ACK", async () => {
    const target = await appDownloadTarget();
    const before = await readAckState(target);
    const now = Math.floor(Date.now() / 1000), expiresAt = now + 30;
    const proof = await hmacHex(
      env.RELAY_INTERNAL_KEY,
      legacyRichInternalProofMessage({
        ...target.gateway.access,
        deviceId: target.deviceId,
        deviceGeneration: target.deviceGeneration,
        capabilityRevision: target.capabilityRevision,
        acceptedCapabilities: [...acceptedCapabilities],
        method: "GET",
        path: `/v1/media-internal/${target.mediaId}/${target.eventId}`,
        expiresAt,
      }),
    );
    await runInDurableObject(target.gateway.stub, async (instance) => {
      const bindings = Reflect.get(instance, "env");
      const names = [
        "RELAY_INTERNAL_PROOF_PREVIOUS_FORMAT",
        "RELAY_INTERNAL_PROOF_PREVIOUS_KEY_VERSION",
        "RELAY_INTERNAL_PROOF_CUTOVER_AT",
      ];
      const originalConfig = Object.fromEntries(
        names.map((name) => [name, Reflect.get(bindings, name)]),
      );
      Object.assign(bindings, {
        RELAY_INTERNAL_PROOF_PREVIOUS_FORMAT: "1",
        RELAY_INTERNAL_PROOF_PREVIOUS_KEY_VERSION: "0",
        RELAY_INTERNAL_PROOF_CUTOVER_AT: String(now),
      });
      const bucket = actualMediaBucket();
      let gets = 0;
      instance.testSetMediaBucket(
        new Proxy(bucket, {
          get(target, property) {
            if (property === "get") {
              return (...args: Parameters<R2Bucket["get"]>) => {
                gets++;
                return Reflect.apply(target.get, target, args);
              };
            }
            const value = Reflect.get(target, property);
            return typeof value === "function" ? value.bind(target) : value;
          },
        }),
      );
      let enter!: () => void, release!: () => void;
      const entered = new Promise<void>((resolve) => enter = resolve),
        held = new Promise<void>((resolve) => release = resolve);
      const originalSign = crypto.subtle.sign.bind(crypto.subtle);
      const clock = vi.spyOn(Date, "now").mockReturnValue(now * 1000);
      const sign = vi.spyOn(crypto.subtle, "sign").mockImplementation(
        async (...args) => {
          const value = await originalSign(...args);
          enter();
          await held;
          return value;
        },
      );
      try {
        const pending = internalAppDownload(
          target,
          { proof, expiresAt },
          (request) => instance.fetch(request),
        );
        void pending.catch(() => undefined);
        await entered;
        clock.mockReturnValue((now + 31) * 1000);
        release();
        const response = await pending;
        expect(response.status).toBe(503);
        expect(response.headers.get("retry-after")).toBe("1");
        expect(await response.json()).toEqual({
          error: "temporarily_unavailable",
        });
        expect(response.headers.get("content-disposition")).toBeNull();
        expect(gets).toBe(0);
      } finally {
        release();
        sign.mockRestore();
        clock.mockRestore();
        Object.assign(bindings, originalConfig);
        instance.testSetMediaBucket(bucket);
      }
    });
    expect(await readAckState(target)).toEqual(before);
  });

  it("rechecks a revoked device after metadata decrypt before reading R2", async () => {
    const target = await appDownloadTarget();
    await runInDurableObject(target.gateway.stub, (instance) => {
      Reflect.set(instance, "testMetadataFenceMediaGets", 0);
      const actual = actualMediaBucket();
      instance.testSetMediaBucket(new Proxy(actual, {
        get(bucket, property) {
          if (property === "get") {
            return (...args: Parameters<R2Bucket["get"]>) => {
              const calls = Reflect.get(instance, "testMetadataFenceMediaGets");
              Reflect.set(
                instance,
                "testMetadataFenceMediaGets",
                typeof calls === "number" ? calls + 1 : 1,
              );
              return Reflect.apply(bucket.get, bucket, args);
            };
          }
          const member = Reflect.get(bucket, property);
          return typeof member === "function" ? member.bind(bucket) : member;
        },
      }));
    });
    await target.gateway.stub.testArmCryptoBarrier("decrypt");
    const pending = appDownload(target);
    void pending.catch(() => undefined);
    try {
      await target.gateway.stub.testWaitForCryptoBarrier();
      expect(await target.gateway.stub.deleteDevice({
        ...target.gateway.access,
        deviceId: target.deviceId,
      })).toBe(true);
      await target.gateway.stub.testReleaseCryptoBarrier();
      const response = await pending;
      expect(response.status).not.toBe(200);
      expect(await runInDurableObject(target.gateway.stub, (instance) =>
        Reflect.get(instance, "testMetadataFenceMediaGets"))).toBe(0);
    } finally {
      await target.gateway.stub.testReleaseCryptoBarrier();
      await pending.catch(() => undefined);
    }
  });

  it.each(["profile", "link", "ack", "account"] as const)(
    "rechecks %s authority after a held R2 get before plaintext",
    async (mutation) => {
      const target = await appDownloadTarget();
      await installHeldAppMediaGet(target);
      const pending = appDownload(target);
      void pending.catch(() => undefined);
      try {
        await waitForAppDownloadFlag(target, "testAppMediaGetStarted");
        await mutateAppDownloadAuthority(target, mutation);
        await releaseHeldAppMediaRead(target);
        const response = await pending;
        expect(response.status).not.toBe(200);
        expect(await appDownloadInstanceNumber(
          target,
          "testAppMediaGetCount",
        )).toBe(1);
      } finally {
        await releaseHeldAppMediaRead(target);
        await pending.catch(() => undefined);
      }
    },
  );

  it("sends zero bytes when an event link vanishes during the first R2 read", async () => {
    const target = await appDownloadTarget();
    await installHeldAppMediaBody(target, 0);
    const response = await appDownload(target);
    expect(response.status).toBe(200);
    const observed = observeBody(response);
    await waitForAppDownloadFlag(target, "testAppMediaReadHeld");
    await mutateAppDownloadAuthority(target, "link");
    await releaseHeldAppMediaRead(target);
    const result = await observed;
    expect(result.bytes).toBe(0);
    expect(result.error).not.toBeNull();
  });

  it("stops the remaining chunks when the current profile drops midstream", async () => {
    const chunkBytes = 256 * 1024;
    const body = new Uint8Array(chunkBytes + 1).fill(19);
    const target = await appDownloadTarget(body);
    await installHeldAppMediaBody(target, chunkBytes + 96);
    const response = await appDownload(target);
    expect(response.status).toBe(200);
    if (response.body === null) throw new Error("download_body_missing");
    const reader = response.body.getReader();
    try {
      let firstChunkBytes = 0;
      while (firstChunkBytes < chunkBytes) {
        const item = await reader.read();
        if (item.done) break;
        firstChunkBytes += item.value.byteLength;
      }
      expect(firstChunkBytes).toBe(chunkBytes);
      await waitForAppDownloadFlag(target, "testAppMediaReadHeld");
      await mutateAppDownloadAuthority(target, "profile");
      await releaseHeldAppMediaRead(target);
      let remaining = 0;
      let caught: unknown;
      try {
        while (true) {
          const item = await reader.read();
          if (item.done) break;
          remaining += item.value.byteLength;
        }
      } catch (error) {
        caught = error;
      }
      expect(remaining).toBe(0);
      expect(caught).not.toBeUndefined();
    } finally {
      await releaseHeldAppMediaRead(target);
      await reader.cancel().catch(() => undefined);
      reader.releaseLock();
    }
  });

  it("shares two stream permits across distinct gateways without reading rejection", async () => {
    const uploads: Array<{
      gateway: Awaited<ReturnType<typeof enrollGateway>>;
      channelId: string;
      deviceId: string;
      deviceGeneration: string;
      capabilityRevision: number;

    }> = [];
    for (let index = 0; index < 3; index += 1) {
      const gateway = await enrollGateway();
  await qualifyMediaGateway(gateway);
      const channel = await gateway.stub.createChannel({
        ...gateway.access,
        displayName: `Admission ${index}`,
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

      uploads.push({
        gateway,
        channelId: channel.channelId,
        deviceId,
        deviceGeneration: device.deviceGeneration,
        capabilityRevision: profile.capabilityRevision,
      });
    }
    const first = heldUpload(uploads[0]!, 1);
    const second = heldUpload(uploads[1]!, 2);
    try {
      expect(await waitForHeldUpload(uploads[0]!)).toEqual({
        payloadPutStarted: true,
        payloadWriters: 1,
      });
      expect(await waitForHeldUpload(uploads[1]!)).toEqual({
        payloadPutStarted: true,
        payloadWriters: 1,
      });

      await runInDurableObject(
        uploads[2]!.gateway.stub,
        async (instance, state) => {
          const stateBefore = admissionUploadState(state);
          let rejectedPulls = 0;
          const rejectedBody = new ReadableStream<Uint8Array>({
            pull(controller) {
              rejectedPulls += 1;
              controller.enqueue(Uint8Array.of(3));
              controller.close();
            },
          }, { highWaterMark: 0 });
          const rejected = instance.uploadAppMedia(
            admissionUploadInput(uploads[2]!, 3, rejectedBody),
          );
          void rejected.catch(() => undefined);
          await expectRpcFailure(rejected, "media_admission_busy");
          expect(rejectedPulls).toBe(0);
          expect(admissionUploadState(state)).toEqual(stateBefore);
        },
      );

      await Promise.all([
        releaseHeldUpload(uploads[0]!),
        releaseHeldUpload(uploads[1]!),
      ]);
      await expect(Promise.all([first.result, second.result])).resolves.toEqual([
        expect.objectContaining({
          first: true,
          status: expect.objectContaining({ state: "ready" }),
        }),
        expect.objectContaining({
          first: true,
          status: expect.objectContaining({ state: "ready" }),
        }),
      ]);
      expect(await heldUploadPulls(uploads[0]!)).toBe(1);
      expect(await heldUploadPulls(uploads[1]!)).toBe(1);
    } finally {
      try {
        await Promise.all([
          releaseHeldUpload(uploads[0]!),
          releaseHeldUpload(uploads[1]!),
        ]);
      } finally {
        await Promise.allSettled([first.result, second.result]);
      }
    }
  });

  it("fits one maximal legal media event in the negotiated page budget", async () => {
    const gateway = await enrollGateway();
  await qualifyMediaGateway(gateway);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Maximal media page",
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
      capabilities: ["long_text", "private_media"],
    });
    const acceptedCapabilities = [
      "typed_text_actions",
      "typed_text_events",
      "history_gaps",
      "private_media",
      "long_text",
    ] as const;
    const byte = Uint8Array.of(9);
    const digest = hex(new Uint8Array(await crypto.subtle.digest(
      "SHA-256",
      byte,
    )));
    const mediaActionId = crypto.randomUUID();
    const clientMessageId = crypto.randomUUID();
    const upload = await gateway.stub.uploadAppMedia({
      ...gateway.access,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      capabilityRevision: profile.capabilityRevision,
      acceptedCapabilities: [...acceptedCapabilities],
      media: {
        mediaActionId,
        clientMessageId,
        channelId: channel.channelId,
        mediaKind: "document",
        mime: `application/${"x".repeat(115)}`,
        filename: "🧿".repeat(255),
        size: 1,
        declaredSha256: digest,
      },
      body: byteStream(byte),
    });
    const mediaId = upload.status.mediaId;
    if (mediaId === null) throw new Error("test_media_id_missing");
    const caption = "🧿".repeat(4_096);
    const accepted = await gateway.stub.submitUserMedia({
      ...gateway.access,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      capabilityRevision: profile.capabilityRevision,
      acceptedCapabilities: [...acceptedCapabilities],
      action: {
        type: "send_media",
        channelId: channel.channelId,
        clientMessageId,
        mediaActionId,
        mediaId,
        mediaKind: "document",
        caption,
      },
    });
    const page = await gateway.stub.readEventsV2({
      ...gateway.access,
      deviceId,
      deviceGeneration: device.deviceGeneration,
      capabilityRevision: profile.capabilityRevision,
      acceptedCapabilities: [...acceptedCapabilities],
      afterCursor: 0,
      limit: 1,
    });
    expect(page.kind).toBe("events");
    expect(page.events).toHaveLength(1);
    expect(page.events[0]).toMatchObject({
      eventId: accepted.eventId,
      sequence: accepted.sequence,
      content: caption,
    });
    expect(new TextEncoder().encode(JSON.stringify(page)).byteLength)
      .toBeLessThanOrEqual(128 * 1_024);
  });
});
