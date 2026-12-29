// SPDX-License-Identifier: MIT
import { setPaidCloudPlan } from "./cloud-grant-fixture";
import { connectStockFixtureHermes, fixtureClientIp } from "./stock-fixture";
/**
 * An agent can deliver a whole document package: a spreadsheet, a PDF, a
 * combined ZIP and several XML files. Every one of them must arrive.
 *
 * Stock Hermes (`gateway/relay/adapter.py` `_send_media`) sends a package one
 * file at a time: POST /relay/media, then a `send_media` op naming the upload.
 * Any refusal on either leg makes stock fall back to that generic notice.
 */
import { runInDurableObject, SELF } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import {
  MAX_MEDIA_PLAINTEXT_BYTES,
  MAX_REFERENCED_MEDIA_BYTES,
  MAX_UNREFERENCED_MEDIA_OBJECTS,
} from "../src/limits";
import { createDescriptorFrame } from "../src/protocol";
import {
  enrollGateway,
  hermesAuthToken,
  qualifyMediaGateway,
  type EnrolledGateway,
  type SocketDriver,
} from "./helpers";

interface Linked {
  gateway: EnrolledGateway;
  hermes: SocketDriver;
  channelId: string;
  userId: string;
}

async function linkedGateway(): Promise<Linked> {
  const gateway = await enrollGateway();
  await qualifyMediaGateway(gateway);
  const channel = await gateway.stub.createChannel({
    ...gateway.access,
    displayName: "Documents",
  });
  const deviceId = crypto.randomUUID();
  const device = await gateway.stub.registerDevice({
    ...gateway.access,
    deviceId,
  });
  await gateway.stub.putCapabilityProfile({
    ...gateway.access,
    deviceId,
    deviceGeneration: device.deviceGeneration,
    expectedRevision: 0,
    capabilities: ["private_media"],
  });
  const hermes = await connectStockFixtureHermes(gateway);
  hermes.send({ type: "hello", platform: "relay", botId: "" });
  expect(await hermes.next()).toEqual(createDescriptorFrame("linked", true));
  await gateway.stub.submitUserMessage({
    ...gateway.access,
    channelId: channel.channelId,
    clientMessageId: crypto.randomUUID(),
    text: "send me the package",
  });
  const inbound = await hermes.next() as {
    event: { source: { user_id: string } };
    bufferId: string;
  };
  hermes.send({ type: "inbound_ack", bufferId: inbound.bufferId });
  return {
    gateway,
    hermes,
    channelId: channel.channelId,
    userId: inbound.event.source.user_id,
  };
}

function bytesOf(size: number, seed: number): Uint8Array {
  const bytes = new Uint8Array(size);
  let state = seed;
  for (let index = 0; index < size; index += 1) {
    state = (state * 1_103_515_245 + 12_345) >>> 0;
    bytes[index] = state >>> 24;
  }
  return bytes;
}

/** What stock's `RelayMediaClient.upload` sends for one local file. */
async function stockUpload(
  linked: Linked,
  file: { name: string; mime: string; bytes: Uint8Array },
): Promise<Response> {
  const token = await hermesAuthToken(
    linked.gateway.gatewayId,
    linked.gateway.secret,
  );
  return SELF.fetch("https://relay.test/relay/media", {
    method: "POST",
    headers: {
      authorization: `Bearer ${token}`,
      "cf-connecting-ip": fixtureClientIp(linked.gateway.accountId),
      "content-type": file.mime,
      "content-length": String(file.bytes.byteLength),
      "x-media-filename": file.name,
    },
    body: file.bytes,
  });
}

/** Stock's `send_document`: upload, then one `send_media` op. */
async function stockSendDocument(
  linked: Linked,
  file: { name: string; mime: string; bytes: Uint8Array },
): Promise<{ upload: number; uploadError?: string; send?: unknown }> {
  const upload = await stockUpload(linked, file);
  const body = await upload.json() as { id?: string; error?: string };
  if (upload.status !== 201 || body.id === undefined) {
    return { upload: upload.status, uploadError: body.error };
  }
  linked.hermes.send({
    type: "outbound",
    requestId: crypto.randomUUID().replaceAll("-", ""),
    action: {
      op: "send_media",
      chat_id: linked.channelId,
      content: "",
      media_kind: "document",
      source_url: `https://relay.test/relay/media/${body.id}`,
      reply_to: null,
      metadata: { user_id: linked.userId },
    },
  });
  const frame = await linked.hermes.next(10_000) as { result?: unknown };
  return { upload: upload.status, send: frame.result };
}

const XLSX =
  "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet";

describe("a stock document package", () => {
  it("delivers xlsx, pdf, zip and several xml files, back to back", async () => {
    const linked = await linkedGateway();
    try {
      const files = [
        { name: "EXA_payments_01012026.xlsx", mime: XLSX, bytes: bytesOf(48_000, 1) },
        { name: "EXA list of items.pdf", mime: "application/pdf", bytes: bytesOf(310_000, 2) },
        // Just under the 25 MiB stock and relay cap.
        { name: "EXA_bundle_01012026.zip", mime: "application/zip", bytes: bytesOf(MAX_MEDIA_PLAINTEXT_BYTES - 1, 3) },
        { name: "DOC_EXAMPLE_01012026_1.xml", mime: "application/xml", bytes: bytesOf(6_000, 4) },
        { name: "DOC_EXAMPLE_01012026_2.xml", mime: "text/xml", bytes: bytesOf(6_000, 5) },
        { name: "DOC_EXAMPLE_01012026_3.xml", mime: "application/xml", bytes: bytesOf(6_000, 6) },
        { name: "DOC_EXAMPLE_01012026_4.xml", mime: "application/xml", bytes: bytesOf(6_000, 7) },
        { name: "DOC_EXAMPLE_01012026_5.xml", mime: "application/xml", bytes: bytesOf(6_000, 8) },
      ];
      const outcomes = [];
      for (const file of files) {
        outcomes.push({ name: file.name, ...await stockSendDocument(linked, file) });
      }
      expect(outcomes).toEqual(files.map((file) => ({
        name: file.name,
        upload: 201,
        send: { success: true, message_id: expect.any(String) },
      })));
    } finally {
      linked.hermes.close();
    }
  }, 60_000);

  it("accepts a raw file name that contains a comma", async () => {
    const linked = await linkedGateway();
    try {
      expect(await stockSendDocument(linked, {
        name: "Report 1,2.01.2026.pdf",
        mime: "application/pdf",
        bytes: bytesOf(1_000, 9),
      })).toEqual({
        upload: 201,
        send: { success: true, message_id: expect.any(String) },
      });
    } finally {
      linked.hermes.close();
    }
  });

  it("still refuses a file over the size cap before reading it", async () => {
    const linked = await linkedGateway();
    try {
      const token = await hermesAuthToken(
        linked.gateway.gatewayId,
        linked.gateway.secret,
      );
      const response = await SELF.fetch("https://relay.test/relay/media", {
        method: "POST",
        headers: {
          authorization: `Bearer ${token}`,
          "content-type": "application/zip",
          "content-length": String(MAX_MEDIA_PLAINTEXT_BYTES + 1),
          "x-media-filename": "too-big.zip",
        },
      });
      expect(response.status).toBe(413);
      expect(await response.json()).toEqual({ error: "media_too_large" });
    } finally {
      linked.hermes.close();
    }
  });

  it("reports a full reference quota as a retryable unapplied capacity refusal", async () => {
    const linked = await linkedGateway();
    await setPaidCloudPlan(linked.gateway.stub);
    try {
      // Earlier deliveries leave 100 KB of the gateway's reference budget.
      await seedMediaObjects(linked, "READY_REFERENCED", [
        MAX_REFERENCED_MEDIA_BYTES - 100_000,
      ]);
      const small = await stockSendDocument(linked, {
        name: "DOC_EXAMPLE_01012026_5.xml",
        mime: "application/xml",
        bytes: bytesOf(6_000, 10),
      });
      const large = await stockSendDocument(linked, {
        name: "items.pdf",
        mime: "application/pdf",
        bytes: bytesOf(310_000, 11),
      });
      // The small XML lands, the larger file does not.
      expect(small).toEqual({
        upload: 201,
        send: { success: true, message_id: expect.any(String) },
      });
      expect(large).toEqual({
        upload: 201,
        send: {
          success: false,
          error: "relay network capacity temporarily unavailable",
          code: "capacity_unavailable",
          effect: "not_applied",
          retryable: true,
        },
      });
    } finally {
      linked.hermes.close();
    }
  });

  it("answers a full upload quota with 507 on the stock route", async () => {
    const linked = await linkedGateway();
    try {
      await seedMediaObjects(
        linked,
        "READY_UNREFERENCED",
        Array.from({ length: MAX_UNREFERENCED_MEDIA_OBJECTS }, () => 1),
      );
      const token = await hermesAuthToken(
        linked.gateway.gatewayId,
        linked.gateway.secret,
      );
      // Refused before the body is read, so none is sent: workerd complains
      // about a request stream nobody consumed.
      const response = await SELF.fetch("https://relay.test/relay/media", {
        method: "POST",
        headers: {
          authorization: `Bearer ${token}`,
          "content-type": "application/pdf",
          "content-length": "1000",
          "x-media-filename": "items.pdf",
        },
      });
      expect(response.status).toBe(507);
      expect(await response.json()).toEqual({ error: "media_quota_exceeded" });
    } finally {
      linked.hermes.close();
    }
  });
});

/** Inventory rows only: the quota counts rows, not R2 objects. */
async function seedMediaObjects(
  linked: Linked,
  state: "READY_REFERENCED" | "READY_UNREFERENCED",
  sizes: number[],
): Promise<void> {
  const now = Date.now();
  await runInDurableObject(linked.gateway.stub, (_instance, storage) => {
    for (const size of sizes) {
      const id = crypto.randomUUID();
      storage.storage.sql.exec(
        `INSERT INTO media_objects
         (media_id,media_action_id,r2_key,state,direction,plaintext_size,
          encoded_size,physical_attempt_id,envelope_key_version,r2_etag,
          created_at,expires_at,revision)
         VALUES (?,?,?,?,'hermes_to_app',?,1,?,1,'etag',?,?,1)`,
        `seed-${id}`, `seed-action-${id}`, `seed-key-${id}`, state, size,
        `seed-attempt-${id}`, now, now + 60 * 60_000,
      );
    }
  });
}
