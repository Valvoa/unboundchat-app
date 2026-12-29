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
  it("binds context and ready replay to exact authenticated bytes", async () => {
    const gateway = await enrollGateway();
  await qualifyMediaGateway(gateway);
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Media",
    });
    const deviceId = crypto.randomUUID();
    const registered = await gateway.stub.registerDevice({
      ...gateway.access,
      deviceId,
    });
    const profile = await gateway.stub.putCapabilityProfile({
      ...gateway.access,
      deviceId,
      deviceGeneration: registered.deviceGeneration,
      expectedRevision: 0,
      capabilities: ["private_media"],
    });
    const query = new URLSearchParams({
      protocolVersion: "2",
      accept,
      deviceId,
      deviceGeneration: registered.deviceGeneration,
      capabilityRevision: String(profile.capabilityRevision),
    });
    const contextQuery = new URLSearchParams(query);
    contextQuery.delete("deviceId");
    const context = await SELF.fetch(
      `https://relay.test/v1/relay/gateways/${gateway.gatewayId}/devices/${deviceId}/media-context?${contextQuery}`,
      { headers: { authorization: `Bearer test-account:${gateway.accountId}` } },
    );
    expect(context.status).toBe(200);
    expect(await context.json()).toEqual({
      protocolVersion: 2,
      type: "media_context",
      gatewayId: gateway.gatewayId,
      accountGeneration: gateway.access.accountGeneration,
      gatewayGeneration: gateway.access.gatewayGeneration,
      deviceId,
      deviceGeneration: registered.deviceGeneration,
      capabilityRevision: profile.capabilityRevision,
    });
    const cancelledId = crypto.randomUUID();
    const cancelledUrl =
      `https://relay.test/v1/relay/gateways/${gateway.gatewayId}/media-actions/${cancelledId}?${query}`;
    expect((await SELF.fetch(cancelledUrl, { method: "DELETE", headers: {
      authorization: `Bearer test-account:${gateway.accountId}`,
          "cf-connecting-ip": fixtureClientIp(gateway.accountId),
    } })).status).toBe(204);
    const cancelled = await SELF.fetch(cancelledUrl, { headers: {
      authorization: `Bearer test-account:${gateway.accountId}`,
          "cf-connecting-ip": fixtureClientIp(gateway.accountId),
    } });
    expect(cancelled.status).toBe(200);
    expect(await cancelled.json()).toEqual({
      protocolVersion: 2,
      type: "media_action_status",
      gatewayId: gateway.gatewayId,
      mediaActionId: cancelledId,
      mediaId: null,
      state: "cancelled",
      uploadIntent: null,
      sendIntent: null,
      verifiedSha256: null,
      acceptedResult: null,
    });
    const body = new TextEncoder().encode("exact private bytes");
    const digest = hex(new Uint8Array(await crypto.subtle.digest("SHA-256", body)));
    const mediaActionId = crypto.randomUUID();
    const clientMessageId = crypto.randomUUID();
    const headers = {
      authorization: `Bearer test-account:${gateway.accountId}`,
          "cf-connecting-ip": fixtureClientIp(gateway.accountId),
      "content-type": "image/png",
      "content-length": String(body.byteLength),
      "x-media-filename-utf8": base64Url("photo ☃.png"),
      "x-media-action-id": mediaActionId,
      "x-client-message-id": clientMessageId,
      "x-hermes-channel-id": channel.channelId,
      "x-media-kind": "image",
      "x-media-sha256": digest,
    };
    const url = `https://relay.test/v1/relay/gateways/${gateway.gatewayId}/media?${query}`;
    const first = await SELF.fetch(url, { method: "POST", headers, body });
    expect(first.status).toBe(201);
    const ready = await first.json() as Record<string, unknown>;
    expect(ready).toMatchObject({
      protocolVersion: 2,
      type: "media_action_status",
      gatewayId: gateway.gatewayId,
      mediaActionId,
      state: "ready",
      verifiedSha256: digest,
    });
    const replay = await SELF.fetch(url, { method: "POST", headers, body });
    expect(replay.status).toBe(200);
    expect(await replay.json()).toEqual(ready);
    const conflict = await SELF.fetch(url, {
      method: "POST",
      headers,
      body: new TextEncoder().encode("different private b"),
    });
    expect(conflict.status).toBe(409);
    expect(await conflict.json()).toEqual({ error: "media_action_conflict" });
    let conflictPulls = 0;
    const conflictBody = new ReadableStream<Uint8Array>({
      pull(controller) {
        conflictPulls += 1;
        controller.enqueue(body);
        controller.close();
      },
    });
    await Promise.resolve();
    const pullsBeforeConflict = conflictPulls;
    await expectRpcFailure(gateway.stub.uploadAppMedia({
      ...gateway.access,
      deviceId,
      deviceGeneration: registered.deviceGeneration,
      capabilityRevision: profile.capabilityRevision,
      acceptedCapabilities: accept.split(",") as Array<
        "typed_text_actions" | "typed_text_events" | "history_gaps" |
        "private_media"
      >,
      media: {
        mediaActionId,
        clientMessageId,
        channelId: channel.channelId,
        mediaKind: "image",
        mime: "image/webp",
        filename: "photo ☃.png",
        size: body.byteLength,
        declaredSha256: digest,
      },
      body: conflictBody,
    }), "media_action_conflict");
    expect(conflictPulls).toBe(pullsBeforeConflict);
    await expectRpcFailure(gateway.stub.uploadAppMedia({
      ...gateway.access,
      deviceId,
      deviceGeneration: registered.deviceGeneration,
      capabilityRevision: profile.capabilityRevision,
      acceptedCapabilities: [
        "typed_text_actions",
        "typed_text_events",
        "history_gaps",
        "private_media",
      ],
      media: {
        mediaActionId,
        clientMessageId,
        channelId: channel.channelId,
        mediaKind: "image",
        mime: "image/png",
        filename: "photo ☃.png",
        size: body.byteLength,
        declaredSha256: digest,
      },
      body: byteStream(body.subarray(0, body.byteLength - 1)),
    }), "media_body_length_mismatch");

    const mediaId = ready.mediaId as string;
    const sent = await SELF.fetch(
      `https://relay.test/v1/relay/gateways/${gateway.gatewayId}/actions?${query}`,
      {
        method: "POST",
        headers: {
          authorization: `Bearer test-account:${gateway.accountId}`,
          "cf-connecting-ip": fixtureClientIp(gateway.accountId),
          "content-type": "application/json",
        },
        body: JSON.stringify({
          type: "send_media",
          channelId: channel.channelId,
          clientMessageId,
          mediaActionId,
          mediaId,
          mediaKind: "image",
          caption: "snowman",
        }),
      },
    );
    expect(sent.status).toBe(201);
    const accepted = await sent.json() as {
      eventId: string;
      sequence: number;
    };
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec<{
        submission_event_sequence: number | null;
      }>(
        `SELECT submission_event_sequence FROM media_actions
         WHERE media_action_id=?`,
        mediaActionId,
      ).one().submission_event_sequence).toBe(accepted.sequence);
    });
    const sentReplay = await SELF.fetch(
      `https://relay.test/v1/relay/gateways/${gateway.gatewayId}/actions?${query}`,
      {
        method: "POST",
        headers: {
          authorization: `Bearer test-account:${gateway.accountId}`,
          "cf-connecting-ip": fixtureClientIp(gateway.accountId),
          "content-type": "application/json",
        },
        body: JSON.stringify({
          type: "send_media",
          channelId: channel.channelId,
          clientMessageId,
          mediaActionId,
          mediaId,
          mediaKind: "image",
          caption: "snowman",
        }),
      },
    );
    expect(sentReplay.status).toBe(201);
    expect(await sentReplay.json()).toEqual(accepted);
    const committed = await SELF.fetch(
      `https://relay.test/v1/relay/gateways/${gateway.gatewayId}/media-actions/${mediaActionId}?${query}`,
      { headers: { authorization: `Bearer test-account:${gateway.accountId}` } },
    );
    expect(committed.status).toBe(200);
    const committedStatus = {
      ...ready,
      state: "committed",
      sendIntent: {
        type: "send_media",
        channelId: channel.channelId,
        clientMessageId,
        mediaActionId,
        mediaId,
        mediaKind: "image",
        caption: "snowman",
      },
      acceptedResult: accepted,
    };
    expect(await committed.json()).toEqual(committedStatus);
    const page = await SELF.fetch(
      `https://relay.test/v1/relay/gateways/${gateway.gatewayId}/events?${query}&after=0&limit=10`,
      { headers: { authorization: `Bearer test-account:${gateway.accountId}` } },
    );
    expect(page.status).toBe(200);
    expect(await page.json()).toMatchObject({
      events: [{
        eventId: accepted.eventId,
        sequence: accepted.sequence,
        content: "snowman",
        metadata: {
          version: 3,
          contentKind: "media",
          media: { mediaId, sha256: digest },
          recipient: { responsibility: "media_required" },
        },
      }],
    });
    const downloadQuery = new URLSearchParams(query);
    downloadQuery.set("eventId", accepted.eventId);
    const advancedProfile = await gateway.stub.putCapabilityProfile({
      ...gateway.access,
      deviceId,
      deviceGeneration: registered.deviceGeneration,
      expectedRevision: profile.capabilityRevision,
      capabilities: ["long_text", "private_media"],
    });
    downloadQuery.set(
      "capabilityRevision",
      String(advancedProfile.capabilityRevision),
    );
    const download = await SELF.fetch(
      `https://relay.test/v1/relay/gateways/${gateway.gatewayId}/media/${mediaId}?${downloadQuery}`,
      { headers: {
        authorization: `Bearer test-account:${gateway.accountId}`,
          "cf-connecting-ip": fixtureClientIp(gateway.accountId),
        "x-unbound-account-id": "forged",
        "x-unbound-account-generation": "forged",
        "x-unbound-gateway-id": "forged",
        "x-unbound-gateway-generation": "forged",
        "x-unbound-device-id": crypto.randomUUID(),
        "x-unbound-device-generation": crypto.randomUUID(),
        "x-unbound-capability-revision": "999",
        "x-unbound-accepted-capabilities": "private_media",
        "x-unbound-relay-internal-expires": "9999999999",
        "x-unbound-relay-internal-proof": "forged",
      } },
    );
    expect(download.status).toBe(200);
    expect(download.headers.get("content-length")).toBe(String(body.byteLength));
    expect(new Uint8Array(await download.arrayBuffer())).toEqual(body);
    const ackQuery = new URLSearchParams(query);
    ackQuery.delete("deviceId");
    ackQuery.set(
      "capabilityRevision",
      String(advancedProfile.capabilityRevision),
    );
    const ackUrl = `https://relay.test/v1/relay/gateways/${gateway.gatewayId}/devices/${deviceId}/ack?${ackQuery}`;
    const plainAck = await SELF.fetch(ackUrl, {
      method: "POST",
      headers: {
        authorization: `Bearer test-account:${gateway.accountId}`,
          "cf-connecting-ip": fixtureClientIp(gateway.accountId),
        "content-type": "application/json",
      },
      body: JSON.stringify({ throughCursor: accepted.sequence }),
    });
    expect(plainAck.status).toBe(409);
    expect(await plainAck.json()).toEqual({ error: "media_disposition_required" });
    const savedAckBody = JSON.stringify({
      throughCursor: accepted.sequence,
      mediaDispositions: [{
        eventId: accepted.eventId,
        mediaId,
        disposition: "saved",
        size: body.byteLength,
        sha256: digest,
      }],
    });
    const saved = await SELF.fetch(ackUrl, {
      method: "POST",
      headers: {
        authorization: `Bearer test-account:${gateway.accountId}`,
          "cf-connecting-ip": fixtureClientIp(gateway.accountId),
        "content-type": "application/json",
      },
      body: savedAckBody,
    });
    expect(saved.status).toBe(200);
    const savedResponse = await saved.json();
    expect(savedResponse).toMatchObject({
      throughCursor: accepted.sequence,
      mediaDispositions: [{
        eventId: accepted.eventId,
        mediaId,
        disposition: "saved",
      }],
    });
    const lostResponseRetry = await SELF.fetch(ackUrl, {
      method: "POST",
      headers: {
        authorization: `Bearer test-account:${gateway.accountId}`,
          "cf-connecting-ip": fixtureClientIp(gateway.accountId),
        "content-type": "application/json",
      },
      body: savedAckBody,
    });
    expect(lostResponseRetry.status).toBe(200);
    expect(await lostResponseRetry.json()).toEqual(savedResponse);
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec("DELETE FROM media_links WHERE media_id=?", mediaId);
      state.storage.sql.exec("DELETE FROM media_objects WHERE media_id=?", mediaId);
    });
    const receiptQuery = new URLSearchParams(query);
    receiptQuery.set(
      "capabilityRevision",
      String(advancedProfile.capabilityRevision),
    );
    const payloadFreeUploadReplay = await SELF.fetch(
      `https://relay.test/v1/relay/gateways/${gateway.gatewayId}/media?${receiptQuery}`,
      { method: "POST", headers, body },
    );
    expect(payloadFreeUploadReplay.status).toBe(200);
    expect(await payloadFreeUploadReplay.json()).toEqual(committedStatus);
    const payloadFreeReplay = await SELF.fetch(
      `https://relay.test/v1/relay/gateways/${gateway.gatewayId}/actions?${receiptQuery}`,
      {
        method: "POST",
        headers: {
          authorization: `Bearer test-account:${gateway.accountId}`,
          "cf-connecting-ip": fixtureClientIp(gateway.accountId),
          "content-type": "application/json",
        },
        body: JSON.stringify({
          type: "send_media",
          channelId: channel.channelId,
          clientMessageId,
          mediaActionId,
          mediaId,
          mediaKind: "image",
          caption: "snowman",
        }),
      },
    );
    expect(payloadFreeReplay.status).toBe(201);
    expect(await payloadFreeReplay.json()).toEqual(accepted);
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE media_actions SET expires_at=? WHERE media_action_id=?",
        Date.now() - 1,
        mediaActionId,
      );
    });
    const expiredUploadReplay = await SELF.fetch(
      `https://relay.test/v1/relay/gateways/${gateway.gatewayId}/media?${receiptQuery}`,
      { method: "POST", headers, body },
    );
    expect(expiredUploadReplay.status).toBe(410);
    expect(await expiredUploadReplay.json()).toEqual({
      error: "media_action_expired",
    });
  });

  it("persists saved and declined ACK receipts across deletion and restart", async () => {
    for (const outcome of ["saved", "failed"] as const) {
      const target = await appDownloadTarget();
      const disposition = outcome === "saved"
        ? savedDisposition(target)
        : declinedDisposition(target);
      const response = await mediaAck(target, [disposition]);
      expect(response).toEqual({
        throughCursor: target.sequence,
        deviceGeneration: target.deviceGeneration,
        mediaDispositions: [{
          eventId: target.eventId,
          mediaId: target.mediaId,
          disposition: outcome,
        }],
      });
      const committed = await readAckState(target);
      expect(committed.events).toEqual([]);
      expect(committed.recipients).toEqual([]);
      expect(committed.links).toEqual([]);
      expect(committed.device?.media_ack_replay_json).not.toBeNull();

      await evictDurableObject(target.gateway.stub, { webSockets: "close" });
      const restarted = env.GATEWAY_RELAY.getByName(target.gateway.gatewayId);
      const beforeReplay = await readAckState(target, restarted);
      expect(beforeReplay).toEqual(committed);
      expect(await mediaAck(target, [disposition], {}, restarted))
        .toEqual(response);
      expect(await readAckState(target, restarted)).toEqual(beforeReplay);
    }
  });

  it("binds replay to every disposition field and ordered input", async () => {
    const target = await appDownloadTarget();
    const original = savedDisposition(target);
    const response = await mediaAck(target, [original]);
    const committed = await readAckState(target);
    const changed: Array<{ name: string; value: MediaDispositionInput }> = [
      {
        name: "event",
        value: { ...original, eventId: crypto.randomUUID() },
      },
      {
        name: "media",
        value: { ...original, mediaId: crypto.randomUUID() },
      },
      {
        name: "outcome",
        value: declinedDisposition(target),
      },
      {
        name: "size",
        value: { ...original, size: target.body.byteLength + 1 },
      },
      {
        name: "hash",
        value: { ...original, sha256: "0".repeat(64) },
      },
    ];
    for (const change of changed) {
      await expectRpcFailure(
        mediaAck(target, [change.value]),
        "invalid_media_dispositions",
      );
      expect(await readAckState(target), change.name).toEqual(committed);
    }
    expect(await mediaAck(target, [original])).toEqual(response);

    const declinedTarget = await appDownloadTarget();
    const declined = declinedDisposition(declinedTarget);
    const declinedResponse = await mediaAck(declinedTarget, [declined]);
    const declinedState = await readAckState(declinedTarget);
    await expectRpcFailure(
      mediaAck(declinedTarget, [{ ...declined, reason: "storage_error" }]),
      "invalid_media_dispositions",
    );
    expect(await readAckState(declinedTarget)).toEqual(declinedState);
    expect(await mediaAck(declinedTarget, [declined]))
      .toEqual(declinedResponse);

    const multi = await appDownloadTarget();
    const later = await addAppMediaEvent(
      multi,
      new TextEncoder().encode("ordered second ACK bytes"),
    );
    const ordered = [savedDisposition(multi), savedDisposition(later)];
    const orderedResponse = await mediaAck(
      multi,
      ordered,
      { throughCursor: later.sequence },
    );
    const orderedState = await readAckState(multi);
    await expectRpcFailure(
      mediaAck(multi, [...ordered].reverse(), {
        throughCursor: later.sequence,
      }),
      "invalid_media_dispositions",
    );
    expect(await readAckState(multi)).toEqual(orderedState);
    expect(await mediaAck(multi, ordered, { throughCursor: later.sequence }))
      .toEqual(orderedResponse);
  });

  it("uses the current profile, preserves receipts through text ACKs, and clears generations", async () => {
    const target = await appDownloadTarget();
    const disposition = savedDisposition(target);
    const mediaResponse = await mediaAck(target, [disposition]);
    await expectRpcFailure(target.gateway.stub.acknowledge({
      ...target.gateway.access,
      deviceId: target.deviceId,
      deviceGeneration: crypto.randomUUID(),
      throughCursor: target.sequence,
    }), "device_generation_mismatch");

    const advanced = await target.gateway.stub.putCapabilityProfile({
      ...target.gateway.access,
      deviceId: target.deviceId,
      deviceGeneration: target.deviceGeneration,
      expectedRevision: target.capabilityRevision,
      capabilities: ["long_text", "private_media"],
    });
    expect(await mediaAck(target, [disposition], {
      capabilityRevision: advanced.capabilityRevision,
    })).toEqual(mediaResponse);
    await expectRpcFailure(mediaAck(target, [disposition]),
      "stale_capability_profile");
    await expectRpcFailure(mediaAck(target, [disposition], {
      capabilityRevision: advanced.capabilityRevision,
      acceptedCapabilities: acceptedCapabilities.slice(0, 3),
    }), "unsupported_capabilities");

    const dropped = await target.gateway.stub.putCapabilityProfile({
      ...target.gateway.access,
      deviceId: target.deviceId,
      deviceGeneration: target.deviceGeneration,
      expectedRevision: advanced.capabilityRevision,
      capabilities: ["long_text"],
    });
    await expectRpcFailure(mediaAck(target, [disposition], {
      capabilityRevision: dropped.capabilityRevision,
    }), "unsupported_capabilities");
    const restored = await target.gateway.stub.putCapabilityProfile({
      ...target.gateway.access,
      deviceId: target.deviceId,
      deviceGeneration: target.deviceGeneration,
      expectedRevision: dropped.capabilityRevision,
      capabilities: ["long_text", "private_media"],
    });

    const receiptBeforeText = await readAckState(target);
    const text = await target.gateway.stub.submitUserMessage({
      ...target.gateway.access,
      channelId: target.channelId,
      clientMessageId: crypto.randomUUID(),
      text: "later plain text ACK",
    });
    expect(await target.gateway.stub.acknowledge({
      ...target.gateway.access,
      deviceId: target.deviceId,
      deviceGeneration: target.deviceGeneration,
      throughCursor: text.sequence,
    })).toEqual({
      throughCursor: text.sequence,
      deviceGeneration: target.deviceGeneration,
    });
    const receiptAfterText = await readAckState(target);
    expect(receiptAfterText.device?.media_ack_replay_json)
      .toBe(receiptBeforeText.device?.media_ack_replay_json);
    expect(receiptAfterText.device?.media_ack_replay_expires_at)
      .toBe(receiptBeforeText.device?.media_ack_replay_expires_at);
    expect(await mediaAck(target, [disposition], {
      capabilityRevision: restored.capabilityRevision,
    })).toEqual(mediaResponse);

    const replacement = await appDownloadTarget();
    await mediaAck(replacement, [savedDisposition(replacement)]);
    expect(await replacement.gateway.stub.deleteDevice({
      ...replacement.gateway.access,
      deviceId: replacement.deviceId,
    })).toBe(true);
    const revoked = await readAckState(replacement);
    expect(revoked.device).toMatchObject({
      media_ack_replay_json: null,
      media_ack_replay_expires_at: 0,
    });
    await expectRpcFailure(
      mediaAck(replacement, [savedDisposition(replacement)]),
      "device_not_found",
    );
    const registered = await replacement.gateway.stub.registerDevice({
      ...replacement.gateway.access,
      deviceId: replacement.deviceId,
    });
    expect(registered.deviceGeneration).not.toBe(replacement.deviceGeneration);
    const fresh = await readAckState(replacement);
    expect(fresh.device).toMatchObject({
      last_ack_cursor: 0,
      media_ack_replay_json: null,
      media_ack_replay_expires_at: 0,
    });
    await expectRpcFailure(
      mediaAck(replacement, [savedDisposition(replacement)]),
      "device_generation_mismatch",
    );
  });

  it("replaces the latest receipt, stores 28 days, and clears expiry", async () => {
    const target = await appDownloadTarget();
    const firstDisposition = savedDisposition(target);
    await mediaAck(target, [firstDisposition]);
    const later = await addAppMediaEvent(
      target,
      new TextEncoder().encode("newer receipt bytes"),
    );
    const laterDisposition = declinedDisposition(later);
    const laterResponse = await mediaAck(target, [laterDisposition], {
      throughCursor: later.sequence,
    });
    const replaced = await readAckState(target);
    await expectRpcFailure(mediaAck(target, [firstDisposition]),
      "invalid_media_dispositions");
    expect(await readAckState(target)).toEqual(replaced);
    expect(await mediaAck(target, [laterDisposition], {
      throughCursor: later.sequence,
    })).toEqual(laterResponse);

    const receipt = requiredReceipt(replaced);
    expect(replaced.device!.media_ack_replay_expires_at - receipt.commitTime)
      .toBe(28 * 24 * 60 * 60_000);
    await runInDurableObject(target.gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        `UPDATE devices SET media_ack_replay_expires_at = ?
         WHERE device_id = ?`,
        Date.now() - 1,
        target.deviceId,
      );
    });
    expect(await runDurableObjectAlarm(target.gateway.stub)).toBe(true);
    const expired = await readAckState(target);
    expect(expired.device).toMatchObject({
      media_ack_replay_json: null,
      media_ack_replay_expires_at: 0,
    });
    expect(expired.device!.expires_at).toBeGreaterThan(Date.now());
    expect(await currentAlarm(target.gateway.stub)).toBeGreaterThan(Date.now());
    await expectRpcFailure(mediaAck(target, [laterDisposition], {
      throughCursor: later.sequence,
    }), "invalid_media_dispositions");
    expect(await readAckState(target)).toEqual(expired);
  });

  it("rejects corrupt replay receipts without changing storage", async () => {
    const target = await appDownloadTarget();
    const disposition = savedDisposition(target);
    const response = await mediaAck(target, [disposition]);
    const correct = await readAckState(target);
    const receipt = requiredReceipt(correct);
    const correctJson = correct.device!.media_ack_replay_json!;
    const correctExpiry = correct.device!.media_ack_replay_expires_at;
    const futureCommit = Date.now() + 60_000;
    const corruptions = [
      {
        name: "well-formed response ID",
        json: JSON.stringify({
          ...receipt,
          responseDispositions: [{
            ...receipt.responseDispositions[0]!,
            eventId: crypto.randomUUID(),
          }],
        }),
        expiry: correctExpiry,
      },
      {
        name: "well-formed response outcome",
        json: JSON.stringify({
          ...receipt,
          responseDispositions: [{
            ...receipt.responseDispositions[0]!,
            disposition: "failed",
          }],
        }),
        expiry: correctExpiry,
      },
      { name: "malformed", json: "{", expiry: correctExpiry },
      {
        name: "oversize",
        json: JSON.stringify({ value: "x".repeat(200_000) }),
        expiry: correctExpiry,
      },
      {
        name: "future time",
        json: JSON.stringify({ ...receipt, commitTime: futureCommit }),
        expiry: futureCommit + 28 * 24 * 60 * 60_000,
      },
      {
        name: "invalid format",
        json: JSON.stringify({ ...receipt, formatVersion: 2 }),
        expiry: correctExpiry,
      },
    ];
    for (const corruption of corruptions) {
      await writeAckReceipt(
        target,
        corruption.json,
        corruption.expiry,
      );
      const corruptState = await readAckState(target);
      await expectRpcFailure(
        mediaAck(target, [disposition]),
        "invalid_media_dispositions",
      );
      expect(await readAckState(target), corruption.name)
        .toEqual(corruptState);
      await writeAckReceipt(target, correctJson, correctExpiry);
    }
    expect(await mediaAck(target, [disposition])).toEqual(response);
  });

  it.each(["media_ack_intent", "media_ack_decrypt"] as const)(
    "replays the winner for exact duplicates held at %s",
    async (barrier) => {
      const target = await appDownloadTarget();
      const disposition = savedDisposition(target);
      await target.gateway.stub.testArmCryptoBarrier(barrier);
      const first = mediaAck(target, [disposition]);
      void first.catch(() => undefined);
      try {
        await target.gateway.stub.testWaitForCryptoBarrier();
        const winner = await mediaAck(target, [disposition]);
        await target.gateway.stub.testReleaseCryptoBarrier();
        expect(await first).toEqual(winner);
        expect(await mediaAck(target, [disposition])).toEqual(winner);
      } finally {
        await target.gateway.stub.testReleaseCryptoBarrier();
        await first.catch(() => undefined);
      }
    },
  );
});
