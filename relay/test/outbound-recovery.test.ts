// SPDX-License-Identifier: MIT
import {
  env,
  evictDurableObject,
  runInDurableObject,
} from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { hmacHex } from "../src/crypto";
import { stableJson } from "../src/protocol";
import {
  connectHermes,
  enrollGateway,
  type EnrolledGateway,
  type SocketDriver,
} from "./helpers";

describe("outbound crash recovery", () => {
  it.each(["send","edit"] as const)("leaves a valid %s request retryable under temporary event capacity", async(op)=>{
    const gateway=await enrollGateway();
    const channel=await gateway.stub.createChannel({...gateway.access,displayName:"Capacity retry"});
    const first=await readyHermes(gateway.gatewayId,gateway.secret);
    first.send({type:"outbound",requestId:"capacity-source",action:{op:"send",chat_id:channel.channelId,message_id:"capacity-target",content:"before"}});
    expect(await first.next()).toMatchObject({result:{success:true}});
    await runInDurableObject(gateway.stub,(_instance,state)=>{
      state.storage.sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<2000)
        INSERT INTO app_events(event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
        SELECT 'capacity-filler-'||x,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,0,1 FROM n,app_events WHERE event_id=(SELECT event_id FROM app_events LIMIT 1)`);
      state.storage.sql.exec("INSERT INTO active_event_refs SELECT sequence,channel_id,LENGTH(nonce)+LENGTH(ciphertext) FROM app_events WHERE event_id LIKE 'capacity-filler-%'");
    });
    const action={op,chat_id:channel.channelId,message_id:op==="edit"?"capacity-target":"capacity-new",content:"after capacity"};
    first.send({type:"outbound",requestId:"capacity-retry",action});
    expect(await first.next()).toMatchObject({type:"outbound_result",requestId:"capacity-retry",result:{success:false,code:"capacity_unavailable",effect:"not_applied",retryable:true}});
    first.close();
    await runInDurableObject(gateway.stub,(_instance,state)=>{
      expect(state.storage.sql.exec("SELECT COUNT(*) AS count FROM outbound_requests WHERE request_id='capacity-retry'").one().count).toBe(0);
      state.storage.sql.exec("DELETE FROM app_events WHERE event_id LIKE 'capacity-filler-%'");
    });
    const retry=await readyHermes(gateway.gatewayId,gateway.secret);
    retry.send({type:"outbound",requestId:"capacity-retry",action});
    const success=await retry.next();expect(success).toMatchObject({result:{success:true}});
    retry.send({type:"outbound",requestId:"capacity-retry",action});expect(await retry.next()).toEqual(success);
    retry.close();
  });
  it("closes and retries after transient content preparation fails", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Prepare retry",
    });
    const action = {
      op: "send",
      chat_id: channel.channelId,
      content: "retry after key recovery",
    };
    const first = await readyHermes(gateway.gatewayId, gateway.secret);
    await gateway.stub.testSetDataKeyConfig({
      RELAY_DATA_KEYS: "{}",
      RELAY_DATA_KEY_VERSION: "1",
    });

    first.send({ type: "outbound", requestId: "prepare-retry", action });
    expect(await socketResultOrClose(first)).toEqual({
      close: { code: 1011, reason: "temporarily_unavailable" },
    });
    await expectStoredCounts(gateway.stub, "prepare-retry", 0, 0, 0);

    await gateway.stub.testSetDataKeyConfig(validDataKeyConfig);
    const retry = await readyHermes(gateway.gatewayId, gateway.secret);
    retry.send({ type: "outbound", requestId: "prepare-retry", action });
    const success = await retry.next();
    expect(success).toMatchObject({
      requestId: "prepare-retry",
      result: { success: true, message_id: "prepare-retry" },
    });
    retry.send({ type: "outbound", requestId: "prepare-retry", action });
    expect(await retry.next()).toEqual(success);
    await expectStoredCounts(gateway.stub, "prepare-retry", 1, 1, 1);
    retry.close();
  });

  it("closes and retries after a transient edit commit fails", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Commit retry",
    });
    const first = await readyHermes(gateway.gatewayId, gateway.secret);
    first.send({
      type: "outbound",
      requestId: "commit-edit-source",
      action: {
        op: "send",
        chat_id: channel.channelId,
        message_id: "commit-edit-target",
        content: "before transient failure",
      },
    });
    expect(await first.next()).toMatchObject({ result: { success: true } });
    const action = {
      op: "edit",
      chat_id: channel.channelId,
      message_id: "commit-edit-target",
      content: "after transient failure",
    };

    await gateway.stub.testArmOutboundFault("during_business_commit");
    first.send({ type: "outbound", requestId: "commit-edit-retry", action });
    expect(await socketResultOrClose(first)).toEqual({
      close: { code: 1011, reason: "temporarily_unavailable" },
    });
    await expectEditState(gateway.stub, "commit-edit-retry", 0, 1, 0);

    const retry = await readyHermes(gateway.gatewayId, gateway.secret);
    retry.send({ type: "outbound", requestId: "commit-edit-retry", action });
    const success = await retry.next();
    expect(success).toMatchObject({
      requestId: "commit-edit-retry",
      result: { success: true, message_id: "commit-edit-target" },
    });
    retry.send({ type: "outbound", requestId: "commit-edit-retry", action });
    expect(await retry.next()).toEqual(success);
    await expectEditState(gateway.stub, "commit-edit-retry", 1, 2, 1);
    retry.close();
  });

  it("retries cleanly after a crash before the business commit", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Before commit",
    });
    const action = {
      op: "send",
      chat_id: channel.channelId,
      content: "saved once after restart",
    };
    const first = await readyHermes(gateway.gatewayId, gateway.secret);

    await gateway.stub.testArmOutboundFault("after_request_reservation");
    first.send({ type: "outbound", requestId: "before-commit", action });
    expect(await first.closed()).toMatchObject({
      code: 1011,
      reason: "temporarily_unavailable",
    });
    await expectStoredCounts(gateway.stub, "before-commit", 0, 0, 0);

    await evictDurableObject(gateway.stub, { webSockets: "close" });
    const restarted = env.GATEWAY_RELAY.getByName(gateway.gatewayId);
    const retry = await readyHermes(gateway.gatewayId, gateway.secret);
    retry.send({ type: "outbound", requestId: "before-commit", action });
    expect(await retry.next()).toMatchObject({
      requestId: "before-commit",
      result: { success: true, message_id: "before-commit" },
    });
    await expectStoredCounts(restarted, "before-commit", 1, 1, 1);
    retry.close();
  });

  it("keeps a successful send result when the reply and delivery crash", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "After send commit",
    });
    const action = {
      op: "send",
      chat_id: channel.channelId,
      content: "durable before the reply",
    };
    const first = await readyHermes(gateway.gatewayId, gateway.secret);

    await gateway.stub.testArmOutboundFault("after_business_commit");
    first.send({ type: "outbound", requestId: "after-send-commit", action });
    expect(await first.closed()).toMatchObject({
      code: 1011,
      reason: "temporarily_unavailable",
    });
    await expectStoredCounts(gateway.stub, "after-send-commit", 1, 1, 1);
    await expectStoredSuccess(gateway.stub, "after-send-commit");

    await evictDurableObject(gateway.stub, { webSockets: "close" });
    const restarted = env.GATEWAY_RELAY.getByName(gateway.gatewayId);
    const retry = await readyHermes(gateway.gatewayId, gateway.secret);
    retry.send({ type: "outbound", requestId: "after-send-commit", action });
    const firstRetry = await retry.next();
    expect(firstRetry).toMatchObject({
      requestId: "after-send-commit",
      result: { success: true, message_id: "after-send-commit" },
    });
    retry.send({ type: "outbound", requestId: "after-send-commit", action });
    expect(await retry.next()).toEqual(firstRetry);
    await expectStoredCounts(restarted, "after-send-commit", 1, 1, 1);
    await runInDurableObject(restarted, async (_instance, state) => {
      expect(await state.storage.getAlarm()).not.toBeNull();
    });
    retry.close();
  });

  it("keeps a successful edit result and applies its revision once", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "After edit commit",
    });
    const hermes = await readyHermes(gateway.gatewayId, gateway.secret);
    hermes.send({
      type: "outbound",
      requestId: "edit-target",
      action: {
        op: "send",
        chat_id: channel.channelId,
        content: "before edit",
      },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    const action = {
      op: "edit",
      chat_id: channel.channelId,
      message_id: "edit-target",
      content: "after edit",
    };

    await gateway.stub.testArmOutboundFault("after_business_commit");
    hermes.send({ type: "outbound", requestId: "edit-once", action });
    expect(await hermes.closed()).toMatchObject({
      code: 1011,
      reason: "temporarily_unavailable",
    });
    await expectStoredSuccess(gateway.stub, "edit-once");

    await evictDurableObject(gateway.stub, { webSockets: "close" });
    const restarted = env.GATEWAY_RELAY.getByName(gateway.gatewayId);
    const retry = await readyHermes(gateway.gatewayId, gateway.secret);
    retry.send({ type: "outbound", requestId: "edit-once", action });
    expect(await retry.next()).toMatchObject({
      requestId: "edit-once",
      result: { success: true, message_id: "edit-target" },
    });
    await runInDurableObject(restarted, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ revision: number }>(
            "SELECT revision FROM messages WHERE message_id = ?",
            "edit-target",
          )
          .one().revision,
      ).toBe(2);
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            `SELECT COUNT(*) AS count FROM app_events
             WHERE message_id = ? AND event_type = 'message_edited'`,
            "edit-target",
          )
          .one().count,
      ).toBe(1);
    });
    retry.close();
  });

  it("makes concurrent same-ID sends return one result and one event", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Concurrent retry",
    });
    const hermes = await readyHermes(gateway.gatewayId, gateway.secret);
    const frame = {
      type: "outbound",
      requestId: "concurrent-send",
      action: {
        op: "send",
        chat_id: channel.channelId,
        content: "one durable answer",
      },
    };

    await gateway.stub.testArmCryptoBarrier("create");
    hermes.send(frame);
    hermes.send(frame);
    await gateway.stub.testWaitForCryptoBarrier();
    await gateway.stub.testReleaseCryptoBarrier();
    const results = await Promise.all([hermes.next(), hermes.next()]);
    expect(results[0]).toEqual(results[1]);
    expect(results[0]).toMatchObject({
      requestId: "concurrent-send",
      result: { success: true, message_id: "concurrent-send" },
    });
    await expectStoredCounts(gateway.stub, "concurrent-send", 1, 1, 1);
    hermes.close();
  });

  it("recovers only a provably committed legacy send", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Legacy send",
    });
    const hermes = await readyHermes(gateway.gatewayId, gateway.secret);
    const committedAction = {
      op: "send",
      chat_id: channel.channelId,
      message_id: "legacy-message",
      content: "already committed",
    };
    hermes.send({
      type: "outbound",
      requestId: "legacy-source",
      action: committedAction,
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    await insertLegacyPlaceholder(
      gateway,
      "legacy-proven-send",
      committedAction,
    );
    hermes.send({
      type: "outbound",
      requestId: "legacy-proven-send",
      action: committedAction,
    });
    expect(await hermes.next()).toMatchObject({
      requestId: "legacy-proven-send",
      result: { success: true, message_id: "legacy-message" },
    });

    const unprovenAction = {
      op: "send",
      chat_id: channel.channelId,
      message_id: "legacy-missing-message",
      content: "cannot prove this ran",
    };
    await insertLegacyPlaceholder(
      gateway,
      "legacy-unproven-send",
      unprovenAction,
    );
    hermes.send({
      type: "outbound",
      requestId: "legacy-unproven-send",
      action: unprovenAction,
    });
    expect(await hermes.closed()).toMatchObject({
      code: 1011,
      reason: "temporarily_unavailable",
    });
    await expectLegacyUnknownState(gateway.stub, "legacy-unproven-send");

    const retry = await readyHermes(gateway.gatewayId, gateway.secret);
    retry.send({
      type: "outbound",
      requestId: "legacy-unproven-send",
      action: unprovenAction,
    });
    expect(await retry.closed()).toMatchObject({
      code: 1011,
      reason: "temporarily_unavailable",
    });
    await expectLegacyUnknownState(gateway.stub, "legacy-unproven-send");
  });

  it("restores cleanup for an unknown legacy result before closing", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Legacy cleanup",
    });
    const action = {
      op: "send",
      chat_id: channel.channelId,
      message_id: "legacy-alarm-message",
      content: "unknown old work",
    };
    const expectedAlarm = await insertLegacyPlaceholder(
      gateway,
      "legacy-alarm-unknown",
      action,
    );
    await runInDurableObject(gateway.stub, async (_instance, state) => {
      await state.storage.deleteAlarm();
      expect(await state.storage.getAlarm()).toBeNull();
    });
    const hermes = await readyHermes(gateway.gatewayId, gateway.secret);

    hermes.send({
      type: "outbound",
      requestId: "legacy-alarm-unknown",
      action,
    });
    expect(await hermes.closed()).toMatchObject({
      code: 1011,
      reason: "temporarily_unavailable",
    });
    await runInDurableObject(gateway.stub, async (_instance, state) => {
      expect(await state.storage.getAlarm()).toBe(expectedAlarm);
    });
  });

  it("never guesses that a legacy edit placeholder caused an edit", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Legacy edit",
    });
    const hermes = await readyHermes(gateway.gatewayId, gateway.secret);
    hermes.send({
      type: "outbound",
      requestId: "legacy-edit-target",
      action: {
        op: "send",
        chat_id: channel.channelId,
        content: "before",
      },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    const action = {
      op: "edit",
      chat_id: channel.channelId,
      message_id: "legacy-edit-target",
      content: "after",
    };
    hermes.send({
      type: "outbound",
      requestId: "legacy-edit-source",
      action,
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    await insertLegacyPlaceholder(gateway, "legacy-edit-unknown", action);
    hermes.send({
      type: "outbound",
      requestId: "legacy-edit-unknown",
      action,
    });
    expect(await hermes.closed()).toMatchObject({
      code: 1011,
      reason: "temporarily_unavailable",
    });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ revision: number }>(
            "SELECT revision FROM messages WHERE message_id = ?",
            "legacy-edit-target",
          )
          .one().revision,
      ).toBe(2);
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            `SELECT COUNT(*) AS count FROM app_events
             WHERE message_id = ? AND event_type = 'message_edited'`,
            "legacy-edit-target",
          )
          .one().count,
      ).toBe(1);
    });
  });

  it("keeps new final failures stable without treating them as pending", async () => {
    const gateway = await enrollGateway();
    const hermes = await readyHermes(gateway.gatewayId, gateway.secret);
    const frame = {
      type: "outbound",
      requestId: "stable-invalid-action",
      action: { op: "not-supported" },
    };
    hermes.send(frame);
    const first = await hermes.next();
    expect(first).toEqual({
      type: "outbound_result",
      requestId: "stable-invalid-action",
      result: { success: false, error: "Action rejected" },
    });
    hermes.send(frame);
    expect(await hermes.next()).toEqual(first);
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ channel_id: string | null }>(
            "SELECT channel_id FROM outbound_requests WHERE request_id = ?",
            "stable-invalid-action",
          )
          .one().channel_id,
      ).toBe("");
    });
    hermes.close();
  });

  it("replays an old stored generic rejection as a safe string", async () => {
    const gateway = await enrollGateway();
    const action = { op: "not-supported", metadata: {} };
    const fingerprint = await hmacHex(
      env.RELAY_INTERNAL_KEY,
      JSON.stringify([
        "unbound-relay-fingerprint:v1",
        "outbound_action",
        gateway.accountId,
        gateway.access.accountGeneration,
        gateway.gatewayId,
        gateway.access.gatewayGeneration,
        stableJson(action),
      ]),
    );
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        `INSERT INTO outbound_requests
         (request_id, channel_id, fingerprint_hash, result_json, expires_at)
         VALUES (?, '', ?, ?, ?)`,
        "historic-generic-rejection",
        fingerprint,
        JSON.stringify({
          success: false,
          error: { code: "invalid_action", message: "Action rejected" },
        }),
        Date.now() + 60_000,
      );
    });
    const hermes = await readyHermes(gateway.gatewayId, gateway.secret);
    const frame = {
      type: "outbound",
      requestId: "historic-generic-rejection",
      action,
    };
    hermes.send(frame);
    const first = await hermes.next();
    expect(first).toEqual({
      type: "outbound_result",
      requestId: "historic-generic-rejection",
      result: { success: false, error: "Action rejected" },
    });
    hermes.send(frame);
    expect(await hermes.next()).toEqual(first);
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(JSON.parse(state.storage.sql.exec<{ result_json: string }>(
        `SELECT result_json FROM outbound_requests
         WHERE request_id = 'historic-generic-rejection'`,
      ).one().result_json)).toEqual({
        success: false,
        error: { code: "invalid_action", message: "Action rejected" },
      });
      expect(state.storage.sql.exec<{ total: number }>(
        `SELECT
          (SELECT COUNT(*) FROM messages) +
          (SELECT COUNT(*) FROM app_events) AS total`,
      ).one().total).toBe(0);
    });
    hermes.close();
  });

  it("denies conflicting reuse without changing the stored work", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Conflict",
    });
    const hermes = await readyHermes(gateway.gatewayId, gateway.secret);
    hermes.send({
      type: "outbound",
      requestId: "stable-conflict",
      action: {
        op: "send",
        chat_id: channel.channelId,
        content: "original",
      },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    hermes.send({
      type: "outbound",
      requestId: "stable-conflict",
      action: {
        op: "send",
        chat_id: channel.channelId,
        content: "changed",
      },
    });
    expect(await hermes.next()).toMatchObject({
      requestId: "stable-conflict",
      result: { success: false },
    });
    expect(
      await gateway.stub.testReadMessageContent({
        access: gateway.access,
        channelId: channel.channelId,
        messageId: "stable-conflict",
      }),
    ).toBe("original");
    await expectStoredCounts(gateway.stub, "stable-conflict", 1, 1, 1);
    hermes.close();
  });

  it("lets archive and channel cleanup win before the commit", async () => {
    for (const race of ["archive", "delete"] as const) {
      const gateway = await enrollGateway();
      const channel = await gateway.stub.createChannel({
        ...gateway.access,
        displayName: `Race ${race}`,
      });
      const hermes = await readyHermes(gateway.gatewayId, gateway.secret);
      const messageId = `${race}-race-message`;
      await gateway.stub.testArmCryptoBarrier("create");
      hermes.send({
        type: "outbound",
        requestId: messageId,
        action: {
          op: "send",
          chat_id: channel.channelId,
          content: "must not commit",
        },
      });
      await gateway.stub.testWaitForCryptoBarrier();
      if (race === "archive") {
        await gateway.stub.patchChannel({
          ...gateway.access,
          channelId: channel.channelId,
          archived: true,
        });
      } else {
        await gateway.stub.deleteChannel({
          ...gateway.access,
          channelId: channel.channelId,
        });
      }
      await gateway.stub.testReleaseCryptoBarrier();
      expect(await hermes.next()).toMatchObject({ result: { success: false } });
      await runInDurableObject(gateway.stub, (_instance, state) => {
        expect(
          state.storage.sql
            .exec<{ count: number }>(
              "SELECT COUNT(*) AS count FROM messages WHERE message_id = ?",
              messageId,
            )
            .one().count,
        ).toBe(0);
        expect(
          state.storage.sql
            .exec<{ count: number }>(
              "SELECT COUNT(*) AS count FROM app_events WHERE message_id = ?",
              messageId,
            )
            .one().count,
        ).toBe(0);
      });
      hermes.close();
    }
  });

  it("lets revoke and expiry cleanup win before the commit", async () => {
    const revoked = await enrollGateway();
    const revokedChannel = await revoked.stub.createChannel({
      ...revoked.access,
      displayName: "Revoke race",
    });
    const revokedHermes = await readyHermes(revoked.gatewayId, revoked.secret);
    await revoked.stub.testArmCryptoBarrier("create");
    revokedHermes.send({
      type: "outbound",
      requestId: "revoke-race-message",
      action: {
        op: "send",
        chat_id: revokedChannel.channelId,
        content: "must be purged",
      },
    });
    await revoked.stub.testWaitForCryptoBarrier();
    expect(await revoked.stub.revoke(revoked.access)).toEqual({ revoked: true });
    await revoked.stub.testReleaseCryptoBarrier();
    expect(await revokedHermes.closed()).toMatchObject({ code: 4401 });
    await runInDurableObject(revoked.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ count: number }>("SELECT COUNT(*) AS count FROM messages")
          .one().count,
      ).toBe(0);
      expect(
        state.storage.sql
          .exec<{ count: number }>("SELECT COUNT(*) AS count FROM app_events")
          .one().count,
      ).toBe(0);
    });

    const expired = await enrollGateway();
    const expiredChannel = await expired.stub.createChannel({
      ...expired.access,
      displayName: "Expiry race",
    });
    const expiredHermes = await readyHermes(expired.gatewayId, expired.secret);
    expiredHermes.send({
      type: "outbound",
      requestId: "expiry-target",
      action: {
        op: "send",
        chat_id: expiredChannel.channelId,
        content: "before expiry",
      },
    });
    expect(await expiredHermes.next()).toMatchObject({ result: { success: true } });
    await expired.stub.testArmCryptoBarrier("edit");
    expiredHermes.send({
      type: "outbound",
      requestId: "expiry-edit",
      action: {
        op: "edit",
        chat_id: expiredChannel.channelId,
        message_id: "expiry-target",
        content: "must not return",
      },
    });
    await expired.stub.testWaitForCryptoBarrier();
    await runInDurableObject(expired.stub, async (instance, state) => {
      const past = Date.now() - 1;
      state.storage.sql.exec(
        "UPDATE messages SET expires_at = ? WHERE message_id = ?",
        past,
        "expiry-target",
      );
      state.storage.sql.exec(
        "UPDATE app_events SET expires_at = ? WHERE message_id = ?",
        past,
        "expiry-target",
      );
      state.storage.sql.exec(
        `UPDATE outbound_requests SET expires_at = ?
         WHERE request_id = 'expiry-target'`,
        past,
      );
      await instance.getStatus(expired.access);
    });
    await expired.stub.testReleaseCryptoBarrier();
    expect(await expiredHermes.next()).toMatchObject({ result: { success: false } });
    await runInDurableObject(expired.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM messages WHERE message_id = ?",
            "expiry-target",
          )
          .one().count,
      ).toBe(0);
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            `SELECT COUNT(*) AS count FROM app_events
             WHERE message_id = ? AND event_type = 'message_edited'`,
            "expiry-target",
          )
          .one().count,
      ).toBe(0);
    });
    expiredHermes.close();
  });
});

async function readyHermes(
  gatewayId: string,
  secret: string,
): Promise<SocketDriver> {
  const socket = await connectHermes(gatewayId, secret);
  socket.send({ type: "hello", platform: "relay", botId: "" });
  expect(await socket.next()).toMatchObject({ type: "descriptor" });
  return socket;
}

async function expectStoredCounts(
  stub: DurableObjectStub<import("../src").GatewayRelay>,
  requestId: string,
  requestCount: number,
  messageCount: number,
  eventCount: number,
): Promise<void> {
  await runInDurableObject(stub, (_instance, state) => {
    expect(
      state.storage.sql
        .exec<{ count: number }>(
          "SELECT COUNT(*) AS count FROM outbound_requests WHERE request_id = ?",
          requestId,
        )
        .one().count,
    ).toBe(requestCount);
    expect(
      state.storage.sql
        .exec<{ count: number }>(
          "SELECT COUNT(*) AS count FROM messages WHERE message_id = ?",
          requestId,
        )
        .one().count,
    ).toBe(messageCount);
    expect(
      state.storage.sql
        .exec<{ count: number }>(
          "SELECT COUNT(*) AS count FROM app_events WHERE message_id = ?",
          requestId,
        )
        .one().count,
    ).toBe(eventCount);
  });
}

async function insertLegacyPlaceholder(
  gateway: EnrolledGateway,
  requestId: string,
  action: Record<string, unknown>,
): Promise<number> {
  const fingerprint = await hmacHex(
    env.RELAY_INTERNAL_KEY,
    JSON.stringify([
      "unbound-relay-fingerprint:v1",
      "outbound_action",
      gateway.accountId,
      gateway.access.accountGeneration,
      gateway.gatewayId,
      gateway.access.gatewayGeneration,
      stableJson(action),
    ]),
  );
  const expiresAt = Date.now() + 60_000;
  await runInDurableObject(gateway.stub, (_instance, state) => {
    state.storage.sql.exec(
      `INSERT INTO outbound_requests
       (request_id, channel_id, fingerprint_hash, result_json, expires_at)
       VALUES (?, NULL, ?, ?, ?)`,
      requestId,
      fingerprint,
      JSON.stringify({
        success: false,
        error: { code: "invalid_action", message: "Action rejected" },
      }),
      expiresAt,
    );
  });
  return expiresAt;
}

async function expectStoredSuccess(
  stub: DurableObjectStub<import("../src").GatewayRelay>,
  requestId: string,
): Promise<void> {
  await runInDurableObject(stub, (_instance, state) => {
    const result = state.storage.sql
      .exec<{ result_json: string }>(
        "SELECT result_json FROM outbound_requests WHERE request_id = ?",
        requestId,
      )
      .one().result_json;
    expect(JSON.parse(result)).toMatchObject({ success: true });
  });
}

async function socketResultOrClose(
  socket: SocketDriver,
): Promise<{ close: { code: number; reason: string } } | { frame: unknown }> {
  return Promise.race([
    socket.closed().then((close) => ({ close })),
    socket.next().then((frame) => ({ frame })),
  ]);
}

async function expectEditState(
  stub: DurableObjectStub<import("../src").GatewayRelay>,
  requestId: string,
  requestCount: number,
  revision: number,
  editEventCount: number,
): Promise<void> {
  await runInDurableObject(stub, (_instance, state) => {
    expect(
      state.storage.sql
        .exec<{ count: number }>(
          "SELECT COUNT(*) AS count FROM outbound_requests WHERE request_id = ?",
          requestId,
        )
        .one().count,
    ).toBe(requestCount);
    expect(
      state.storage.sql
        .exec<{ revision: number }>(
          "SELECT revision FROM messages WHERE message_id = ?",
          "commit-edit-target",
        )
        .one().revision,
    ).toBe(revision);
    expect(
      state.storage.sql
        .exec<{ count: number }>(
          `SELECT COUNT(*) AS count FROM app_events
           WHERE message_id = ? AND event_type = 'message_edited'`,
          "commit-edit-target",
        )
        .one().count,
    ).toBe(editEventCount);
  });
}

async function expectLegacyUnknownState(
  stub: DurableObjectStub<import("../src").GatewayRelay>,
  requestId: string,
): Promise<void> {
  await runInDurableObject(stub, (_instance, state) => {
    const placeholder = state.storage.sql
      .exec<{ channel_id: string | null; result_json: string }>(
        `SELECT channel_id, result_json FROM outbound_requests
         WHERE request_id = ?`,
        requestId,
      )
      .one();
    expect(placeholder.channel_id).toBeNull();
    expect(JSON.parse(placeholder.result_json)).toEqual({
      success: false,
      error: { code: "invalid_action", message: "Action rejected" },
    });
    expect(
      state.storage.sql
        .exec<{ count: number }>(
          "SELECT COUNT(*) AS count FROM messages WHERE message_id = ?",
          "legacy-missing-message",
        )
        .one().count,
    ).toBe(0);
    expect(
      state.storage.sql
        .exec<{ count: number }>(
          "SELECT COUNT(*) AS count FROM app_events WHERE message_id = ?",
          "legacy-missing-message",
        )
        .one().count,
    ).toBe(0);
  });
}

const validDataKeyConfig = {
  RELAY_DATA_KEYS: JSON.stringify({
    1: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
  }),
  RELAY_DATA_KEY_VERSION: "1",
};
