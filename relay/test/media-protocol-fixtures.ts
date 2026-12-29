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


export const acceptedCapabilities = [
  "typed_text_actions",
  "typed_text_events",
  "history_gaps",
  "private_media",
] as const;
export const accept = acceptedCapabilities.join(",");
export const baseAccept = acceptedCapabilities.slice(0, 3).join(",");



export type AdmissionUploadTarget = {
  gateway: Awaited<ReturnType<typeof enrollGateway>>;
  channelId: string;
  deviceId: string;
  deviceGeneration: string;
  capabilityRevision: number;
};

export function heldUpload(target: AdmissionUploadTarget, value: number) {
  const result = runInDurableObject(target.gateway.stub, (instance) => {
    const actual = actualMediaBucket();
    let release: () => void = () => undefined;
    const held = new Promise<void>((resolve) => {
      release = resolve;
    });
    Reflect.set(instance, "testReleaseAdmissionUpload", release);
    Reflect.set(instance, "testAdmissionPayloadPutStarted", false);
    Reflect.set(instance, "testAdmissionSourcePulls", 0);
    const body = new ReadableStream<Uint8Array>({
      async pull(controller) {
        incrementInstanceNumber(instance, "testAdmissionSourcePulls");
        await held;
        controller.enqueue(Uint8Array.of(value));
        controller.close();
      },
      cancel() {
        release();
      },
    }, { highWaterMark: 0 });
    instance.testSetMediaBucket(new Proxy(actual, {
      get(bucket, property) {
        if (property === "put") {
          return (
            key: string,
            payload: ReadableStream<Uint8Array> | Uint8Array,
            options?: R2PutOptions,
          ) => {
            if (!(payload instanceof Uint8Array)) {
              Reflect.set(instance, "testAdmissionPayloadPutStarted", true);
            }
            return bucket.put(key, payload, options);
          };
        }
        const member = Reflect.get(bucket, property);
        return typeof member === "function" ? member.bind(bucket) : member;
      },
    }));
    const upload = instance.uploadAppMedia(
      admissionUploadInput(target, value, body),
    );
    void upload.catch(() => undefined);
    return upload;
  });
  void result.catch(() => undefined);
  return { result };
}

export function admissionUploadInput(
  target: AdmissionUploadTarget,
  value: number,
  body: ReadableStream<Uint8Array>,
) {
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
    ] as const,
    media: {
      mediaActionId: crypto.randomUUID(),
      clientMessageId: crypto.randomUUID(),
      channelId: target.channelId,
      mediaKind: "document" as const,
      mime: "application/octet-stream",
      filename: `admission-${value}.bin`,
      size: 1,
      declaredSha256: value === 1
        ? "4bf5122f344554c53bde2ebb8cd2b7e3d1600ad631c385a5d7cce23c7785459a"
        : value === 2
          ? "dbc1b4c900ffe48d575b5da5c638040125f65db0fe3e24494b76ea986457d986"
          : "084fed08b978af4d7d196a7446a86b58009e636b611db16211b65a9aadff29c5",
    },
    body,
  };
}

export async function waitForHeldUpload(target: AdmissionUploadTarget): Promise<{
  payloadPutStarted: boolean;
  payloadWriters: number;
}> {
  const deadlineAt = Date.now() + 2_000;
  while (true) {
    const facts = await runInDurableObject(
      target.gateway.stub,
      (instance, state) => ({
        payloadPutStarted:
          Reflect.get(instance, "testAdmissionPayloadPutStarted") === true,
        payloadWriters: state.storage.sql.exec<{ count: number }>(
          `SELECT COUNT(*) AS count FROM media_object_writes
           WHERE write_kind='PAYLOAD' AND state='IN_PROGRESS'
             AND writer_may_exist=1`,
        ).one().count,
      }),
    );
    if (facts.payloadPutStarted && facts.payloadWriters === 1) return facts;
    if (Date.now() >= deadlineAt) {
      throw new Error("admission_upload_not_started");
    }
    await new Promise((resolve) => setTimeout(resolve, 5));
  }
}

export async function releaseHeldUpload(target: AdmissionUploadTarget): Promise<void> {
  await runInDurableObject(target.gateway.stub, (instance) => {
    const release = Reflect.get(instance, "testReleaseAdmissionUpload");
    if (typeof release === "function") release();
  });
}

export async function heldUploadPulls(target: AdmissionUploadTarget): Promise<number> {
  return runInDurableObject(target.gateway.stub, (instance) => {
    const pulls = Reflect.get(instance, "testAdmissionSourcePulls");
    if (typeof pulls !== "number") {
      throw new Error("admission_upload_pulls_missing");
    }
    return pulls;
  });
}

export function admissionUploadState(state: DurableObjectState): {
  actions: number;
  objects: number;
  writes: number;
} {
  return {
    actions: state.storage.sql.exec<{ count: number }>(
      "SELECT COUNT(*) AS count FROM media_actions",
    ).one().count,
    objects: state.storage.sql.exec<{ count: number }>(
      "SELECT COUNT(*) AS count FROM media_objects",
    ).one().count,
    writes: state.storage.sql.exec<{ count: number }>(
      "SELECT COUNT(*) AS count FROM media_object_writes",
    ).one().count,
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

export interface AppDownloadTarget {
  gateway: Awaited<ReturnType<typeof enrollGateway>>;
  channelId: string;
  deviceId: string;
  deviceGeneration: string;
  capabilityRevision: number;
  mediaId: string;
  eventId: string;
  sequence: number;
  body: Uint8Array;
  sha256: string;
  url: string;

}

export async function appDownloadTarget(
  body = new TextEncoder().encode("held app download bytes"),
): Promise<AppDownloadTarget> {
  const gateway = await enrollGateway();
  await qualifyMediaGateway(gateway);
  const channel = await gateway.stub.createChannel({
    ...gateway.access,
    displayName: "Held app download",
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
  const sha256 = hex(new Uint8Array(await crypto.subtle.digest(
    "SHA-256",
    body,
  )));
  const mediaActionId = crypto.randomUUID();
  const clientMessageId = crypto.randomUUID();
  const uploaded = await gateway.stub.uploadAppMedia({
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
      mime: "application/octet-stream",
      filename: "held.bin",
      size: body.byteLength,
      declaredSha256: sha256,
    },
    body: byteStream(body),
  });
  const mediaId = uploaded.status.mediaId;
  if (mediaId === null) throw new Error("test_media_id_missing");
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
      caption: "held",
    },
  });
  const query = new URLSearchParams({
    protocolVersion: "2",
    accept,
    deviceId,
    deviceGeneration: device.deviceGeneration,
    capabilityRevision: String(profile.capabilityRevision),
    eventId: accepted.eventId,
  });
  return {
    gateway,
    channelId: channel.channelId,
    deviceId,
    deviceGeneration: device.deviceGeneration,
    capabilityRevision: profile.capabilityRevision,
    mediaId,
    eventId: accepted.eventId,
    sequence: accepted.sequence,
    body,
    sha256,
    url:
      `https://relay.test/v1/relay/gateways/${gateway.gatewayId}/media/${mediaId}?${query}`,
  };
}

export interface AppMediaEvent {
  eventId: string;
  mediaId: string;
  sequence: number;
  body: Uint8Array;
  sha256: string;
}

export interface AckState {
  device: {
    device_id: string;
    device_generation: string;
    expires_at: number;
    revoked_at: number | null;
    last_ack_cursor: number;
    revision: number;
    capability_revision: number;
    capability_names: string;
    media_ack_replay_json: string | null;
    media_ack_replay_expires_at: number;
  } | null;
  recipients: Array<{
    event_sequence: number;
    device_id: string;
    acknowledged: number;
    device_generation: string;
    capability_revision_at_event: number;
    responsibility: string;
    disposition: string | null;
    media_id: string | null;
    disposition_size: number | null;
    disposition_sha256: string | null;
    disposition_reason: string | null;
  }>;
  events: Array<{ sequence: number; event_id: string }>;
  links: Array<{ media_id: string; link_id: string }>;
}

export interface StoredAckReceipt {
  commitTime: number;
  responseDispositions: Array<{
    eventId: string;
    mediaId: string;
    disposition: "saved" | "failed";
  }>;
}

export type GatewayStub = Awaited<ReturnType<typeof enrollGateway>>["stub"];

export function savedDisposition(target: AppMediaEvent): MediaDispositionInput {
  return {
    eventId: target.eventId,
    mediaId: target.mediaId,
    disposition: "saved",
    size: target.body.byteLength,
    sha256: target.sha256,
  };
}

export function declinedDisposition(target: AppMediaEvent): MediaDispositionInput {
  return {
    eventId: target.eventId,
    mediaId: target.mediaId,
    disposition: "failed",
    reason: "user_declined",
  };
}

export async function mediaAck(
  target: AppDownloadTarget,
  dispositions: readonly MediaDispositionInput[],
  overrides: {
    throughCursor?: number;
    deviceGeneration?: string;
    capabilityRevision?: number;
    acceptedCapabilities?: readonly AppProtocolCapability[];
  } = {},
  stub: GatewayStub = target.gateway.stub,
) {
  return stub.acknowledge({
    ...target.gateway.access,
    deviceId: target.deviceId,
    deviceGeneration: overrides.deviceGeneration ?? target.deviceGeneration,
    capabilityRevision: overrides.capabilityRevision ??
      target.capabilityRevision,
    acceptedCapabilities: [...(
      overrides.acceptedCapabilities ?? acceptedCapabilities
    )],
    throughCursor: overrides.throughCursor ?? target.sequence,
    mediaDispositions: [...dispositions],
  });
}

export async function addAppMediaEvent(
  target: AppDownloadTarget,
  body: Uint8Array,
): Promise<AppMediaEvent> {
  const sha256 = hex(new Uint8Array(await crypto.subtle.digest(
    "SHA-256",
    body,
  )));
  const mediaActionId = crypto.randomUUID();
  const clientMessageId = crypto.randomUUID();
  const uploaded = await target.gateway.stub.uploadAppMedia({
    ...target.gateway.access,
    deviceId: target.deviceId,
    deviceGeneration: target.deviceGeneration,
    capabilityRevision: target.capabilityRevision,
    acceptedCapabilities: [...acceptedCapabilities],
    media: {
      mediaActionId,
      clientMessageId,
      channelId: target.channelId,
      mediaKind: "document",
      mime: "application/octet-stream",
      filename: "ack-followup.bin",
      size: body.byteLength,
      declaredSha256: sha256,
    },
    body: byteStream(body),
  });
  const mediaId = uploaded.status.mediaId;
  if (mediaId === null) throw new Error("test_media_id_missing");
  const accepted = await target.gateway.stub.submitUserMedia({
    ...target.gateway.access,
    deviceId: target.deviceId,
    deviceGeneration: target.deviceGeneration,
    capabilityRevision: target.capabilityRevision,
    acceptedCapabilities: [...acceptedCapabilities],
    action: {
      type: "send_media",
      channelId: target.channelId,
      clientMessageId,
      mediaActionId,
      mediaId,
      mediaKind: "document",
      caption: "ACK follow-up",
    },
  });
  return {
    eventId: accepted.eventId,
    mediaId,
    sequence: accepted.sequence,
    body,
    sha256,
  };
}

export async function readAckState(
  target: AppDownloadTarget,
  stub: GatewayStub = target.gateway.stub,
): Promise<AckState> {
  return runInDurableObject(stub, (_instance, state) => ({
    device: state.storage.sql.exec<AckState["device"] & object>(
      `SELECT device_id,device_generation,expires_at,revoked_at,
              last_ack_cursor,revision,capability_revision,capability_names,
              media_ack_replay_json,media_ack_replay_expires_at
       FROM devices WHERE device_id=?`,
      target.deviceId,
    ).toArray()[0] ?? null,
    recipients: state.storage.sql.exec<AckState["recipients"][number]>(
      `SELECT event_sequence,device_id,acknowledged,device_generation,
              capability_revision_at_event,responsibility,disposition,
              media_id,disposition_size,disposition_sha256,disposition_reason
       FROM event_recipients WHERE device_id=? ORDER BY event_sequence`,
      target.deviceId,
    ).toArray(),
    events: state.storage.sql.exec<AckState["events"][number]>(
      `SELECT sequence,event_id FROM app_events
       WHERE sequence=? AND event_id=?`,
      target.sequence,
      target.eventId,
    ).toArray(),
    links: state.storage.sql.exec<AckState["links"][number]>(
      `SELECT media_id,link_id FROM media_links
       WHERE link_kind='app_event' AND link_id=?`,
      target.eventId,
    ).toArray(),
  }));
}

export function requiredReceipt(state: AckState): StoredAckReceipt {
  const serialized = state.device?.media_ack_replay_json;
  if (serialized === null || serialized === undefined) {
    throw new Error("test_ack_receipt_missing");
  }
  return JSON.parse(serialized) as StoredAckReceipt;
}

export async function writeAckReceipt(
  target: AppDownloadTarget,
  serialized: string,
  expiresAt: number,
): Promise<void> {
  await runInDurableObject(target.gateway.stub, (_instance, state) => {
    state.storage.sql.exec(
      `UPDATE devices SET media_ack_replay_json=?,
           media_ack_replay_expires_at=? WHERE device_id=?`,
      serialized,
      expiresAt,
      target.deviceId,
    );
  });
}

export async function currentAlarm(stub: GatewayStub): Promise<number | null> {
  return runInDurableObject(stub, (_instance, state) =>
    state.storage.getAlarm());
}

export async function heldMediaAck(
  target: AppDownloadTarget,
  barrier: "media_ack_intent" | "media_ack_decrypt",
): Promise<{
  entered: Promise<void>;
  release: () => Promise<void>;
  result: ReturnType<typeof mediaAck>;
}> {
  await target.gateway.stub.testArmCryptoBarrier(barrier);
  const result = mediaAck(target, [savedDisposition(target)]);
  void result.catch(() => undefined);
  return {
    entered: target.gateway.stub.testWaitForCryptoBarrier(),
    release: () => target.gateway.stub.testReleaseCryptoBarrier(),
    result,
  };
}

export interface TextAckTarget {
  gateway: Awaited<ReturnType<typeof enrollGateway>>;
  deviceId: string;
  deviceGeneration: string;
  sequence: number;
}

export async function textAckTarget(): Promise<TextAckTarget> {
  const gateway = await enrollGateway();
  await qualifyMediaGateway(gateway);
  const channel = await gateway.stub.createChannel({
    ...gateway.access,
    displayName: "Text ACK",
  });
  const deviceId = crypto.randomUUID();
  const device = await gateway.stub.registerDevice({
    ...gateway.access,
    deviceId,
  });
  const event = await gateway.stub.submitUserMessage({
    ...gateway.access,
    channelId: channel.channelId,
    clientMessageId: crypto.randomUUID(),
    text: "plain ACK event",
  });
  return {
    gateway,
    deviceId,
    deviceGeneration: device.deviceGeneration,
    sequence: event.sequence,
  };
}

export function ackPath(target: TextAckTarget | AppDownloadTarget): string {
  return `/v1/relay/gateways/${target.gateway.gatewayId}` +
    `/devices/${target.deviceId}/ack`;
}

export function httpAck(
  target: TextAckTarget | AppDownloadTarget,
  query: URLSearchParams | string,
  body: Record<string, unknown>,
): Promise<Response> {
  const serialized = query.toString();
  const suffix = serialized === "" ? "" : `?${serialized}`;
  return SELF.fetch(`https://relay.test${ackPath(target)}${suffix}`, {
    method: "POST",
    headers: {
      authorization: `Bearer test-account:${target.gateway.accountId}`,
          "cf-connecting-ip": fixtureClientIp(target.gateway.accountId),
      "content-type": "application/json",
    },
    body: JSON.stringify(body),
  });
}

export function appDownload(
  target: AppDownloadTarget,
  signal?: AbortSignal,
): Promise<Response> {
  return SELF.fetch(target.url, {
    headers: {
      authorization: `Bearer test-account:${target.gateway.accountId}`,
          "cf-connecting-ip": fixtureClientIp(target.gateway.accountId),
    },
    signal,
  });
}

export async function internalAppDownload(
  target: AppDownloadTarget,
  overrides: {
    proof?: string;
    accountId?: string;
    capabilityRevision?: number;
    expiresAt?: number;
    method?: "GET" | "POST";
    mediaId?: string;
    eventId?: string;
    query?: string;
  },
  fetcher: (request: Request) => Promise<Response> = request => target.gateway.stub.fetch(request),
): Promise<Response> {
  const accountId = overrides.accountId ?? target.gateway.accountId;
  const capabilityRevision = overrides.capabilityRevision ??
    target.capabilityRevision;
  const expiresAt = overrides.expiresAt ??
    Math.floor(Date.now() / 1_000) + 30;
  const method = overrides.method ?? "GET";
  const mediaId = overrides.mediaId ?? target.mediaId;
  const eventId = overrides.eventId ?? target.eventId;
  const path = `/v1/media-internal/${mediaId}/${eventId}`;
  // Expiry-negative cases are signed at their original issuance time so the
  // gateway, rather than the fixture signer, rejects the expired proof.
  const proof = overrides.proof ?? await signRichInternalProof({
    ...target.gateway.access,
    accountId,
    deviceId: target.deviceId,
    deviceGeneration: target.deviceGeneration,
    capabilityRevision,
    acceptedCapabilities,
    method,
    path,
    expiresAt,
  }, env, expiresAt - 30);
  return fetcher(new Request(
    `https://gateway.internal${path}${overrides.query ?? ""}`,
    {
      method,
      headers: {
        "x-unbound-account-id": accountId,
        "x-unbound-account-generation":
          target.gateway.access.accountGeneration,
        "x-unbound-gateway-id": target.gateway.gatewayId,
        "x-unbound-gateway-generation":
          target.gateway.access.gatewayGeneration,
        "x-unbound-device-id": target.deviceId,
        "x-unbound-app-protocol": "rich",
        "x-unbound-device-generation": target.deviceGeneration,
        "x-unbound-capability-revision": String(capabilityRevision),
        "x-unbound-accepted-capabilities": acceptedCapabilities.join(","),
        "x-unbound-relay-internal-expires": String(expiresAt),
        "x-unbound-relay-internal-proof": proof,
      },
    },
  ));
}

export async function installHeldAppMediaGet(target: AppDownloadTarget): Promise<void> {
  await runInDurableObject(target.gateway.stub, (instance) => {
    const actual = actualMediaBucket();
    let release: () => void = () => undefined;
    const held = new Promise<void>((resolve) => {
      release = resolve;
    });
    Reflect.set(instance, "testReleaseAppMediaRead", release);
    Reflect.set(instance, "testAppMediaGetStarted", false);
    Reflect.set(instance, "testAppMediaGetCount", 0);
    instance.testSetMediaBucket(new Proxy(actual, {
      get(bucket, property) {
        if (property === "get") {
          return async (...args: Parameters<R2Bucket["get"]>) => {
            const count = Reflect.get(instance, "testAppMediaGetCount");
            Reflect.set(
              instance,
              "testAppMediaGetCount",
              typeof count === "number" ? count + 1 : 1,
            );
            Reflect.set(instance, "testAppMediaGetStarted", true);
            await held;
            return Reflect.apply(bucket.get, bucket, args);
          };
        }
        const member = Reflect.get(bucket, property);
        return typeof member === "function" ? member.bind(bucket) : member;
      },
    }));
  });
}

export async function installHeldAppMediaBody(
  target: AppDownloadTarget,
  splitAt: number,
): Promise<void> {
  await runInDurableObject(target.gateway.stub, async (instance, state) => {
    const object = state.storage.sql.exec<{
      r2_key: string;
      r2_etag: string;
      encoded_size: number;
    }>(
      "SELECT r2_key,r2_etag,encoded_size FROM media_objects WHERE media_id=?",
      target.mediaId,
    ).one();
    const stored = await actualMediaBucket().get(object.r2_key);
    if (stored === null || !("body" in stored)) {
      throw new Error("test_stored_media_missing");
    }
    const encoded = new Uint8Array(await stored.arrayBuffer());
    let release: () => void = () => undefined;
    const held = new Promise<void>((resolve) => {
      release = resolve;
    });
    Reflect.set(instance, "testReleaseAppMediaRead", release);
    Reflect.set(instance, "testAppMediaReadHeld", false);
    instance.testSetMediaBucket({
      async get() {
        let offset = 0;
        const body = new ReadableStream<Uint8Array>({
          async pull(controller) {
            if (offset === 0 && splitAt > 0) {
              controller.enqueue(encoded.subarray(0, splitAt));
              offset = splitAt;
              return;
            }
            Reflect.set(instance, "testAppMediaReadHeld", true);
            await held;
            if (offset < encoded.byteLength) {
              controller.enqueue(encoded.subarray(offset));
              offset = encoded.byteLength;
            }
            controller.close();
          },
          cancel() {
            release();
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

export async function releaseHeldAppMediaRead(target: AppDownloadTarget): Promise<void> {
  await runInDurableObject(target.gateway.stub, (instance) => {
    const release = Reflect.get(instance, "testReleaseAppMediaRead");
    if (typeof release === "function") release();
  });
}

export async function waitForAppDownloadFlag(
  target: AppDownloadTarget,
  property: string,
): Promise<void> {
  await Promise.race([
    (async () => {
      while (true) {
        const ready = await runInDurableObject(
          target.gateway.stub,
          (instance) => Reflect.get(instance, property) === true,
        );
        if (ready) return;
        await new Promise((resolve) => setTimeout(resolve, 5));
      }
    })(),
    new Promise<never>((_resolve, reject) => {
      setTimeout(() => reject(new Error(`app_download_flag_missing_${property}`)),
        2_000);
    }),
  ]);
}

export async function appDownloadInstanceNumber(
  target: AppDownloadTarget,
  property: string,
): Promise<number> {
  return runInDurableObject(target.gateway.stub, (instance) => {
    const value = Reflect.get(instance, property);
    if (typeof value !== "number") {
      throw new Error(`app_download_number_missing_${property}`);
    }
    return value;
  });
}

export async function mutateAppDownloadAuthority(
  target: AppDownloadTarget,
  mutation: "profile" | "link" | "ack" | "account",
): Promise<void> {
  if (mutation === "profile") {
    await target.gateway.stub.putCapabilityProfile({
      ...target.gateway.access,
      deviceId: target.deviceId,
      deviceGeneration: target.deviceGeneration,
      expectedRevision: target.capabilityRevision,
      capabilities: [],
    });
    return;
  }
  if (mutation === "link") {
    await runInDurableObject(target.gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        `DELETE FROM media_links WHERE media_id=? AND link_kind='app_event'
         AND link_id=?`,
        target.mediaId,
        target.eventId,
      );
    });
    return;
  }
  if (mutation === "ack") {
    await target.gateway.stub.acknowledge({
      ...target.gateway.access,
      deviceId: target.deviceId,
      deviceGeneration: target.deviceGeneration,
      capabilityRevision: target.capabilityRevision,
      acceptedCapabilities: [...acceptedCapabilities],
      throughCursor: target.sequence,
      mediaDispositions: [{
        eventId: target.eventId,
        mediaId: target.mediaId,
        disposition: "saved",
        size: target.body.byteLength,
        sha256: target.sha256,
      }],
    });
    return;
  }
  await target.gateway.stub.purgeTerminal({
    ...target.gateway.access,
    operationId: crypto.randomUUID(),
    deadlineAt: Date.now() + 5_000,
  });
}

export async function observeBody(
  response: Response,
): Promise<{ bytes: number; error: unknown | null }> {
  if (response.body === null) return { bytes: 0, error: null };
  const reader = response.body.getReader();
  let bytes = 0;
  let caught: unknown | null = null;
  try {
    while (true) {
      const item = await reader.read();
      if (item.done) break;
      bytes += item.value.byteLength;
    }
  } catch (error) {
    caught = error;
  } finally {
    reader.releaseLock();
  }
  return { bytes, error: caught };
}

export function actualMediaBucket(): R2Bucket {
  const bucket = Reflect.get(env, "HERMES_MEDIA_BUCKET");
  if (bucket === null || typeof bucket !== "object") {
    throw new Error("test_media_bucket_missing");
  }
  return bucket as R2Bucket;
}

export function stockGatewayHeaders(
  gateway: Awaited<ReturnType<typeof enrollGateway>>,
  token: string,
): HeadersInit {
  return {
    authorization: `Bearer ${token}`,
    "x-unbound-account-generation": gateway.access.accountGeneration,
    "x-unbound-gateway-generation": gateway.access.gatewayGeneration,
  };
}

export function incrementInstanceNumber(instance: object, property: string): void {
  const value = Reflect.get(instance, property);
  if (typeof value !== "number") {
    throw new Error(`instance_number_missing_${property}`);
  }
  Reflect.set(instance, property, value + 1);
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

export function base64Url(value: string): string {
  const bytes = new TextEncoder().encode(value);
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary).replaceAll("+", "-").replaceAll("/", "_")
    .replace(/=+$/, "");
}

export function hex(bytes: Uint8Array): string {
  return Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
}
