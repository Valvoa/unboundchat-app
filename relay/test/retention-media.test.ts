// SPDX-License-Identifier: MIT
import { runInDurableObject } from "cloudflare:test";
import { expect, it } from "vitest";
import { fixedBaseV2Capabilities } from "../src/app-protocol";
import { connectHermes, enrollGateway, qualifyMediaGateway, withControlledGatewayAlarms } from "./helpers";

it.each(["receipt", "deleted-channel"])("downloads kept stock media after cleanup: %s", async mode => {
  const gateway = await enrollGateway();
  await qualifyMediaGateway(gateway);
  const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Kept media" });
  const deviceId = crypto.randomUUID();
  const device = await gateway.stub.registerDevice({ ...gateway.access, deviceId });
  const profile = await gateway.stub.putCapabilityProfile({ ...gateway.access, deviceId,
    deviceGeneration: device.deviceGeneration, expectedRevision: 0, capabilities: ["private_media"] });
  const admission = { deviceId, deviceGeneration: device.deviceGeneration,
    capabilityRevision: profile.capabilityRevision, acceptedCapabilities: [...fixedBaseV2Capabilities, "private_media"] as const };
  const body = new TextEncoder().encode("kept media bytes");
  const sha256 = [...new Uint8Array(await crypto.subtle.digest("SHA-256", body))].map(x => x.toString(16).padStart(2,"0")).join("");
  const mediaActionId = crypto.randomUUID(), clientMessageId = crypto.randomUUID();
  await withControlledGatewayAlarms(gateway, async () => {
    const uploaded = await gateway.stub.uploadAppMedia({ ...gateway.access, ...admission,
      media: { mediaActionId, clientMessageId, channelId: channel.channelId, mediaKind: "document",
        mime: "text/plain", filename: "kept.txt", size: body.byteLength, declaredSha256: sha256 },
      body: new ReadableStream({ start(controller) { controller.enqueue(body); controller.close(); } }),
    });
    const mediaId = uploaded.status.mediaId!;
    const accepted = await gateway.stub.submitUserMedia({ ...gateway.access, ...admission,
      action: { type: "send_media", channelId: channel.channelId, clientMessageId,
        mediaActionId, mediaId, mediaKind: "document", caption: "kept" },
    });
    const socket = await connectHermes(gateway.gatewayId, gateway.secret);
    try {
      socket.send({ type: "hello", platform: "relay", botId: "" });
      await socket.next();
      expect(await socket.next()).toMatchObject({ type: "inbound", bufferId: accepted.bufferId });
      await runInDurableObject(gateway.stub, async (instance, state) => {
        await instance.webSocketMessage(state.getWebSockets("hermes")[0]!, JSON.stringify({ type: "inbound_ack", bufferId: accepted.bufferId }));
      });
      await gateway.stub.acknowledge({ ...gateway.access, ...admission, throughCursor: accepted.sequence,
        mediaDispositions: [{ eventId: accepted.eventId, mediaId, disposition: "saved", size: body.byteLength, sha256 }] });
      await runInDurableObject(gateway.stub, (_instance, state) => {
        const sql = state.storage.sql;
        expect(sql.exec("SELECT 1 FROM media_links WHERE media_id=? AND link_kind='stock_safety'", mediaId).toArray()).toHaveLength(1);
        sql.exec("UPDATE user_submissions SET expires_at=? WHERE buffer_id=?", Date.now()+60000, accepted.bufferId);
        sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<9999)
          INSERT INTO user_submissions(channel_id,client_message_id,content_hash,buffer_id,event_id,event_sequence,expires_at)
          SELECT ?,'receipt-'||x,'fixture','receipt-'||x,'receipt-'||x,0,? FROM n`, channel.channelId, Date.now()+86400000);
      });
      await gateway.stub.submitUserMessage({ ...gateway.access, channelId: channel.channelId,
        clientMessageId: "force-receipt-eviction", text: "new send" });
      if (mode === "deleted-channel") {
        await runInDurableObject(gateway.stub, (_instance, state) => {
          state.storage.sql.exec("DELETE FROM user_submissions WHERE client_message_id LIKE 'receipt-%'");
        });
        await gateway.stub.deleteChannel({ ...gateway.access, channelId: channel.channelId });
        await runInDurableObject(gateway.stub, (_instance, state) => {
          expect(state.storage.sql.exec("SELECT 1 FROM retention_deleted_channels").toArray()).toHaveLength(0);
          expect(state.storage.sql.exec("SELECT 1 FROM user_submissions WHERE buffer_id=?", accepted.bufferId).toArray()).toHaveLength(1);
        });
      }
      const download = await gateway.stub.downloadStockMedia({ ...gateway.access, mediaId, rangeRequested: false });
      expect(download.status).toBe(200);
      expect(new Uint8Array(await download.arrayBuffer())).toEqual(body);
    } finally { socket.close(); }
  });
}, 30000);
