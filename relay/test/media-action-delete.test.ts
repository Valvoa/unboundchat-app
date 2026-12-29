// SPDX-License-Identifier: MIT
import { fixtureClientIp } from "./stock-fixture";
import { runInDurableObject, SELF } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { enrollGateway, qualifyMediaGateway } from "./helpers";

const accept = "typed_text_actions,typed_text_events,history_gaps,private_media";

async function setup() {
  const gateway = await enrollGateway();
  await qualifyMediaGateway(gateway);
  const channel = await gateway.stub.createChannel({
    ...gateway.access,
    displayName: "Media action DELETE",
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
  const query = new URLSearchParams({
    protocolVersion: "2",
    accept,
    deviceId,
    deviceGeneration: device.deviceGeneration,
    capabilityRevision: String(profile.capabilityRevision),
  });
  const headers = {
    authorization: `Bearer test-account:${gateway.accountId}`,
  };
  const actionUrl = (id: string) =>
    `https://relay.test/v1/relay/gateways/${gateway.gatewayId}/media-actions/${id}?${query}`;
  return { gateway, channel, query, headers, actionUrl, deviceId };
}

async function upload(target: Awaited<ReturnType<typeof setup>>) {
  const actionId = crypto.randomUUID();
  const clientMessageId = crypto.randomUUID();
  const body = Uint8Array.of(1, 2, 3);
  const hash = Array.from(
    new Uint8Array(await crypto.subtle.digest("SHA-256", body)),
    (byte) => byte.toString(16).padStart(2, "0"),
  ).join("");
  const response = await SELF.fetch(
    `https://relay.test/v1/relay/gateways/${target.gateway.gatewayId}/media?${target.query}`,
    {
      method: "POST",
      headers: {
        ...target.headers,

        "cf-connecting-ip": fixtureClientIp(target.gateway.accountId),
        "content-type": "text/plain",
        "content-length": String(body.byteLength),
        "x-media-filename-utf8": "YS50eHQ",
        "x-media-action-id": actionId,
        "x-client-message-id": clientMessageId,
        "x-hermes-channel-id": target.channel.channelId,
        "x-media-kind": "document",
        "x-media-sha256": hash,
      },
      body,
    },
  );
  expect(response.status).toBe(201);
  const status = await response.json() as { mediaId: string; state: string };
  expect(status.state).toBe("ready");
  return { actionId, clientMessageId, mediaId: status.mediaId };
}

describe("media action DELETE", () => {
  it.each(["0", undefined])("accepts an empty DELETE stream with content-length %s", async (length) => {
    const target = await setup();
    const { actionId } = await upload(target);
    const response = await SELF.fetch(target.actionUrl(actionId), {
      method: "DELETE",
      headers: { ...target.headers, ...(length === undefined ? {} : { "content-length": length }) },
      body: new ReadableStream({ start(controller) { controller.close(); } }),
    });
    expect(response.status).toBe(204);
  });

  it("cancels a ready upload and repeats safely", async () => {
    const target = await setup();
    const { actionId } = await upload(target);
    const first = await SELF.fetch(target.actionUrl(actionId), {
      method: "DELETE", headers: target.headers,
    });
    expect(first.status).toBe(204);
    const replay = await SELF.fetch(target.actionUrl(actionId), {
      method: "DELETE", headers: target.headers,
    });
    expect(replay.status).toBe(204);
    const status = await SELF.fetch(target.actionUrl(actionId), {
      headers: target.headers,
    });
    expect(await status.json()).toMatchObject({ state: "cancelled" });
  });

  it("treats an unknown valid action as a repeatable cancellation", async () => {
    const target = await setup();
    const url = target.actionUrl(crypto.randomUUID());
    for (let attempt = 0; attempt < 2; attempt++) {
      const response = await SELF.fetch(url, {
        method: "DELETE", headers: target.headers,
      });
      expect(response.status).toBe(204);
    }
    // The tombstone fences a delayed original POST.
    const status = await SELF.fetch(url, { headers: target.headers });
    expect(await status.json()).toMatchObject({ state: "cancelled" });
  });

  it.each([
    "in_progress", "outcome_unknown", "cleanup_pending", "retryable",
    "ready", "cancel_pending", "cancelled",
  ])("DELETE cancels persisted %s without committing it", async (state) => {
    const target = await setup();
    const { actionId } = await upload(target);
    // Keep the real encrypted intent and R2 bytes. Only move the action journal
    // to each durable recovery boundary that can precede message acceptance.
    await runInDurableObject(target.gateway.stub, (_instance, storage) => {
      storage.storage.sql.exec("UPDATE media_actions SET state=? WHERE media_action_id=?", state, actionId);
    });
    const deletion = await SELF.fetch(target.actionUrl(actionId), {
      method: "DELETE", headers: target.headers, body: "",
    });
    expect(deletion.status).toBe(204);
    const status = await SELF.fetch(target.actionUrl(actionId), { headers: target.headers });
    expect(await status.json()).toMatchObject({ state: "cancelled" });
  });

  it("cancels stored bytes before the ready journal commit", async () => {
    const target = await setup();
    const { actionId } = await upload(target);
    await runInDurableObject(target.gateway.stub, (_instance, storage) => {
      storage.storage.sql.exec("UPDATE media_actions SET state='in_progress' WHERE media_action_id=?", actionId);
      storage.storage.sql.exec("UPDATE media_objects SET state='PREPARING' WHERE media_action_id=?", actionId);
    });
    const deletion = await SELF.fetch(target.actionUrl(actionId), {
      method: "DELETE", headers: target.headers, body: "",
    });
    expect(deletion.status).toBe(204);
    const status = await SELF.fetch(target.actionUrl(actionId), { headers: target.headers });
    expect(await status.json()).toMatchObject({ state: "cancelled" });
  });

  it("returns 410 for an expired receipt", async () => {
    const target = await setup();
    const { actionId } = await upload(target);
    await runInDurableObject(target.gateway.stub, (_instance, storage) => {
      storage.storage.sql.exec("UPDATE media_actions SET expires_at=? WHERE media_action_id=?", Date.now() - 1, actionId);
    });
    const deletion = await SELF.fetch(target.actionUrl(actionId), { method: "DELETE", headers: target.headers, body: "" });
    expect(deletion.status).toBe(410);
    expect(await deletion.json()).toEqual({ error: "media_action_expired" });
  });

  it("rejects malformed IDs, queries, and DELETE bodies with 422", async () => {
    const target = await setup();
    const actionId = crypto.randomUUID();
    const malformedId = await SELF.fetch(target.actionUrl("not-a-uuid"), {
      method: "DELETE", headers: target.headers,
    });
    expect(malformedId.status).toBe(422);
    expect(await malformedId.json()).toEqual({ error: "invalid_media_action_id" });

    const query = new URLSearchParams(target.query);
    query.delete("capabilityRevision");
    const malformedQuery = await SELF.fetch(
      `https://relay.test/v1/relay/gateways/${target.gateway.gatewayId}/media-actions/${actionId}?${query}`,
      { method: "DELETE", headers: target.headers },
    );
    expect(malformedQuery.status).toBe(422);
    expect(await malformedQuery.json()).toEqual({ error: "invalid_request" });

    const body = await SELF.fetch(target.actionUrl(actionId), {
      method: "DELETE", headers: target.headers, body: "{}",
    });
    expect(body.status).toBe(422);
    expect(await body.json()).toEqual({ error: "invalid_request" });
  });

  it("keeps a committed send safe for status reconciliation", async () => {
    const target = await setup();
    const { actionId, clientMessageId, mediaId } = await upload(target);
    const send = await SELF.fetch(
      `https://relay.test/v1/relay/gateways/${target.gateway.gatewayId}/actions?${target.query}`,
      {
        method: "POST",
        headers: { ...target.headers, "cf-connecting-ip": fixtureClientIp(target.gateway.accountId), "content-type": "application/json" },
        body: JSON.stringify({
          type: "send_media",
          channelId: target.channel.channelId,
          clientMessageId,
          mediaActionId: actionId,
          mediaId,
          mediaKind: "document",
          caption: "",
        }),
      },
    );
    expect(send.status).toBe(201);
    const deletion = await SELF.fetch(target.actionUrl(actionId), {
      method: "DELETE", headers: target.headers,
    });
    expect(deletion.status).toBe(409);
    expect(await deletion.json()).toEqual({ error: "media_action_already_committed" });
    const status = await SELF.fetch(target.actionUrl(actionId), {
      headers: target.headers,
    });
    expect(await status.json()).toMatchObject({ state: "committed" });
  });
});
