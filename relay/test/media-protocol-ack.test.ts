// SPDX-License-Identifier: MIT
import { fixtureAppFetch, fixtureClientIp, fixtureRpcOutcome, fixtureRpcValue } from "./stock-fixture";
import {
  env,
  evictDurableObject,
  runDurableObjectAlarm,
  runInDurableObject,
  SELF,
} from "cloudflare:test";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { qualifyMediaGateway, enrollGateway, hermesAuthToken } from "./helpers";
import { signRichInternalProof, hmacHex, legacyRichInternalProofMessage } from "../src/crypto";
import type { AppProtocolCapability } from "../src/app-protocol";
import type { MediaDispositionInput } from "../src/gateway-relay";
import { acceptedCapabilities, accept, baseAccept, AdmissionUploadTarget, heldUpload, admissionUploadInput, waitForHeldUpload, releaseHeldUpload, heldUploadPulls, admissionUploadState, byteStream, AppDownloadTarget, appDownloadTarget, AppMediaEvent, AckState, StoredAckReceipt, GatewayStub, savedDisposition, declinedDisposition, mediaAck, addAppMediaEvent, readAckState, requiredReceipt, writeAckReceipt, currentAlarm, heldMediaAck, TextAckTarget, textAckTarget, ackPath, httpAck, appDownload, internalAppDownload, installHeldAppMediaGet, installHeldAppMediaBody, releaseHeldAppMediaRead, waitForAppDownloadFlag, appDownloadInstanceNumber, mutateAppDownloadAuthority, observeBody, actualMediaBucket, stockGatewayHeaders, incrementInstanceNumber, expectRpcFailure, base64Url, hex } from './media-protocol-fixtures';

describe("private media HTTP protocol", () => {

  it("rejects a different concurrent loser without loser writes", async () => {
    const target = await appDownloadTarget();
    const saved = savedDisposition(target);
    const declined = declinedDisposition(target);
    await target.gateway.stub.testArmCryptoBarrier("media_ack_intent");
    const loser = mediaAck(target, [saved]);
    void loser.catch(() => undefined);
    try {
      await target.gateway.stub.testWaitForCryptoBarrier();
      const winner = await mediaAck(target, [declined]);
      await target.gateway.stub.testReleaseCryptoBarrier();
      await expectRpcFailure(loser, "invalid_media_dispositions");
      const committed = await readAckState(target);
      expect(requiredReceipt(committed).responseDispositions).toEqual([{
        eventId: target.eventId,
        mediaId: target.mediaId,
        disposition: "failed",
      }]);
      expect(await mediaAck(target, [declined])).toEqual(winner);
      expect(await readAckState(target)).toEqual(committed);
    } finally {
      await target.gateway.stub.testReleaseCryptoBarrier();
      await loser.catch(() => undefined);
    }
  });

  describe.each(["profile", "generation"] as const)("held ACK %s mutation", (mutation) => {
    let target: AppDownloadTarget;
    beforeEach(async () => {
      // Enrollment, qualification and upload are fixture work, outside the
      // race's test budget. Each interleaving gets its own real durable state.
      target = await appDownloadTarget();
    });
    it("rejects profile and generation changes while ACK validation waits", async () => {
      const pending = await heldMediaAck(target,
        mutation === "profile" ? "media_ack_intent" : "media_ack_decrypt");
      let settled = false;
      void pending.result.finally(() => { settled = true; }).catch(() => undefined);
      try {
        await pending.entered;
        expect(settled).toBe(false);
        if (mutation === "profile") {
          await target.gateway.stub.putCapabilityProfile({
            ...target.gateway.access,
            deviceId: target.deviceId,
            deviceGeneration: target.deviceGeneration,
            expectedRevision: target.capabilityRevision,
            capabilities: [],
          });
        } else {
          expect(await target.gateway.stub.deleteDevice({
            ...target.gateway.access, deviceId: target.deviceId,
          })).toBe(true);
          const replacement = await target.gateway.stub.registerDevice({
            ...target.gateway.access, deviceId: target.deviceId,
          });
          expect(replacement.deviceGeneration).not.toBe(target.deviceGeneration);
        }
        // Mutation finishes while validation is still held; no ACK may commit.
        expect(settled).toBe(false);
        expect(await readAckState(target)).toMatchObject({
          device: { last_ack_cursor: 0, media_ack_replay_json: null },
        });
        await pending.release();
        await expectRpcFailure(pending.result,
          mutation === "profile" ? "stale_capability_profile" : "device_generation_mismatch");
        expect(await readAckState(target)).toMatchObject({
          device: { last_ack_cursor: 0, media_ack_replay_json: null },
          ...(mutation === "profile" ? { recipients: [{ acknowledged: 0, disposition: null }] } : {}),
        });
      } finally {
        await pending.release();
        await pending.result.catch(() => undefined);
      }
    });
  });

  it.each(["recipient", "event", "expiry"] as const)(
    "does not commit when held ACK %s evidence changes",
    async (mutation) => {
      const target = await appDownloadTarget();
      const pending = await heldMediaAck(target, "media_ack_decrypt");
      try {
        await pending.entered;
        expect(await readAckState(target)).toMatchObject({
          device: { last_ack_cursor: 0, media_ack_replay_json: null },
          recipients: [{ acknowledged: 0, disposition: null }],
        });
        await runInDurableObject(target.gateway.stub, (_instance, state) => {
          if (mutation === "recipient") {
            state.storage.sql.exec(
              `UPDATE event_recipients
               SET capability_revision_at_event=capability_revision_at_event+1
               WHERE event_sequence=? AND device_id=?`,
              target.sequence,
              target.deviceId,
            );
          } else if (mutation === "event") {
            state.storage.sql.exec(
              "UPDATE app_events SET revision=revision+1 WHERE sequence=?",
              target.sequence,
            );
          } else {
            state.storage.sql.exec(
              "UPDATE app_events SET expires_at=? WHERE sequence=?",
              Date.now() - 1,
              target.sequence,
            );
          }
        });
        await pending.release();
        await expectRpcFailure(
          pending.result,
          mutation === "recipient"
            ? "media_disposition_required"
            : "retained_content_unavailable",
        );
        if (mutation === "expiry") {
          await runInDurableObject(target.gateway.stub, (instance) =>
            instance.alarm());
        }
        expect(await readAckState(target)).toMatchObject({
          device: {
            last_ack_cursor: 0,
            media_ack_replay_json: null,
            media_ack_replay_expires_at: 0,
          },
          recipients: mutation === "expiry"
            ? []
            : [{ acknowledged: 0, disposition: null }],
        });
      } finally {
        await pending.release();
        await pending.result.catch(() => undefined);
      }
    },
  );

  it("enforces the shipped HTTP ACK query and keeps base ACKs working", async () => {
    const text = await textAckTarget();
    const implicitBaseQuery = new URLSearchParams({
      protocolVersion: "2",
      deviceGeneration: text.deviceGeneration,
    });
    const implicitBase = await httpAck(text, implicitBaseQuery, {
      throughCursor: text.sequence,
    });
    expect(implicitBase.status).toBe(200);
    expect(await implicitBase.json()).toEqual({
      protocolVersion: 2,
      throughCursor: text.sequence,
      deviceGeneration: text.deviceGeneration,
    });
    const shippedQuery = new URLSearchParams({
      protocolVersion: "2",
      accept,
      deviceGeneration: text.deviceGeneration,
    });
    const shipped = await httpAck(text, shippedQuery, {
      throughCursor: text.sequence,
    });
    expect(shipped.status).toBe(200);
    expect(await shipped.json()).toEqual({
      protocolVersion: 2,
      throughCursor: text.sequence,
      deviceGeneration: text.deviceGeneration,
    });
    for (const query of [
      "protocolVersion=1",
      "",
      "accept=BAD&accept=BAD",
    ]) {
      const base = await httpAck(text, query, {
        throughCursor: text.sequence,
      });
      expect(base.status).toBe(200);
      expect(await base.json()).toEqual({ throughCursor: text.sequence });
    }

    const media = await appDownloadTarget();
    const before = await readAckState(media);
    const plainMediaQuery = new URLSearchParams({
      protocolVersion: "2",
      accept,
      deviceGeneration: media.deviceGeneration,
    });
    const unresolved = await httpAck(media, plainMediaQuery, {
      throughCursor: media.sequence,
    });
    expect(unresolved.status).toBe(409);
    expect(await unresolved.json()).toEqual({
      error: "media_disposition_required",
    });

    const profileQuery = new URLSearchParams(plainMediaQuery);
    profileQuery.set(
      "capabilityRevision",
      String(media.capabilityRevision),
    );
    const body = {
      throughCursor: media.sequence,
      mediaDispositions: [savedDisposition(media)],
    };
    const invalidCases: Array<{
      name: string;
      query: URLSearchParams | string;
      body: Record<string, unknown>;
      status: number;
      error: string;
    }> = [];
    const invalidRevision = new URLSearchParams(profileQuery);
    invalidRevision.set("capabilityRevision", "not-a-number");
    invalidCases.push({
      name: "invalid revision",
      query: invalidRevision,
      body: { throughCursor: media.sequence },
      status: 422,
      error: "invalid_request",
    });
    const duplicateRevision = new URLSearchParams(profileQuery);
    duplicateRevision.append(
      "capabilityRevision",
      String(media.capabilityRevision),
    );
    invalidCases.push({
      name: "duplicate revision",
      query: duplicateRevision,
      body: { throughCursor: media.sequence },
      status: 422,
      error: "invalid_request",
    });
    const missingCapability = new URLSearchParams(profileQuery);
    missingCapability.set("accept", baseAccept);
    invalidCases.push({
      name: "missing private media",
      query: missingCapability,
      body,
      status: 406,
      error: "unsupported_capabilities",
    });
    invalidCases.push({
      name: "media without revision",
      query: plainMediaQuery,
      body,
      status: 422,
      error: "invalid_request",
    });
    invalidCases.push({
      name: "protocol 1 media",
      query: "protocolVersion=1",
      body,
      status: 422,
      error: "invalid_request",
    });
    const redundantDevice = new URLSearchParams(profileQuery);
    redundantDevice.set("deviceId", media.deviceId);
    invalidCases.push({
      name: "redundant path device",
      query: redundantDevice,
      body,
      status: 422,
      error: "invalid_request",
    });
    invalidCases.push({
      name: "unexpected body",
      query: profileQuery,
      body: { ...body, unexpected: true },
      status: 422,
      error: "invalid_request",
    });
    for (const testCase of invalidCases) {
      const response = await httpAck(media, testCase.query, testCase.body);
      expect(response.status, testCase.name).toBe(testCase.status);
      expect(await response.json(), testCase.name)
        .toEqual({ error: testCase.error });
    }
    expect(await readAckState(media)).toEqual(before);
  });

  it("keeps ready stock media unavailable when its environment is off", async () => {
    const gateway = await enrollGateway();
  await qualifyMediaGateway(gateway);
    const token = await hermesAuthToken(gateway.gatewayId, gateway.secret);
    const body = new TextEncoder().encode("disabled stock media");
    const upload = await SELF.fetch("https://relay.test/relay/media", {
      method: "POST",
      headers: {
        authorization: `Bearer ${token}`,
        "content-type": "application/octet-stream",
        "content-length": String(body.byteLength),
        "x-media-filename": "disabled.bin",
      },
      body,
    });
    expect(upload.status).toBe(201);
    const mediaId = (await upload.json() as { id: string }).id;
    let originalEnabled: unknown;
    let environmentChanged = false;
    try {
      originalEnabled = await runInDurableObject(
        gateway.stub,
        (instance) => {
          Reflect.set(instance, "testDisabledStockGets", 0);
          Reflect.set(instance, "testDisabledStockReads", 0);
          const actual = actualMediaBucket();
          instance.testSetMediaBucket(new Proxy(actual, {
            get(bucket, property) {
              if (property === "get") {
                return async (...args: Parameters<R2Bucket["get"]>) => {
                  incrementInstanceNumber(instance, "testDisabledStockGets");
                  const stored = await Reflect.apply(bucket.get, bucket, args);
                  if (stored === null || !("body" in stored)) return stored;
                  const body = stored.body.pipeThrough(new TransformStream({
                    transform(chunk, controller) {
                      incrementInstanceNumber(
                        instance,
                        "testDisabledStockReads",
                      );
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
          const instanceEnv = Reflect.get(instance, "env");
          if (instanceEnv === null || typeof instanceEnv !== "object") {
            throw new Error("test_gateway_environment_missing");
          }
          const enabled = Reflect.get(
            instanceEnv,
            "HERMES_PRIVATE_MEDIA_ENABLED",
          );
          if (!Reflect.set(
            instanceEnv,
            "HERMES_PRIVATE_MEDIA_ENABLED",
            "false",
          )) {
            throw new Error("test_gateway_environment_not_mutable");
          }
          return enabled;
        },
      );
      environmentChanged = true;
      const response = await gateway.stub.fetch(new Request(
        `https://gateway.test/relay/media/${mediaId}`,
        { headers: stockGatewayHeaders(gateway, token) },
      ));
      const error = response.status === 404 ? await response.json() : null;
      if (response.status !== 404 && response.body !== null) {
        await response.body.cancel();
      }
      const calls = await runInDurableObject(gateway.stub, (instance) => ({
        gets: Reflect.get(instance, "testDisabledStockGets"),
        reads: Reflect.get(instance, "testDisabledStockReads"),
      }));
      expect({ status: response.status, error, ...calls }).toEqual({
        status: 404,
        error: { error: "media_unavailable" },
        gets: 0,
        reads: 0,
      });
    } finally {
      await runInDurableObject(gateway.stub, (instance) => {
        const instanceEnv = Reflect.get(instance, "env");
        if (instanceEnv === null || typeof instanceEnv !== "object") {
          throw new Error("test_gateway_environment_missing");
        }
        if (environmentChanged) {
          if (!Reflect.set(
            instanceEnv,
            "HERMES_PRIVATE_MEDIA_ENABLED",
            originalEnabled,
          )) {
            throw new Error("test_gateway_environment_not_mutable");
          }
        }
        instance.testSetMediaBucket(actualMediaBucket());
      });
    }
  });
});
