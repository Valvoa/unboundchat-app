// SPDX-License-Identifier: MIT
import { createExecutionContext, env, runInDurableObject } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { enrollGateway, type EnrolledGateway } from "./helpers";
import { readStockActionReceipt, type StockActionType } from "./stock-action-receipt";
import stockHarness from "./stock-harness";

async function read(gateway: EnrolledGateway, type: StockActionType, channel: string, id: string) {
  return runInDurableObject(gateway.stub, (instance, state) =>
    readStockActionReceipt(instance, state, gateway.access, type, channel, id, env));
}

describe("stock action receipt read", () => {
  it("reads the full committed text result and text without sending another message", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Receipt proof" });
    const action = { type: "send_text", channelId: channel.channelId,
      clientMessageId: "owned-message", text: "Synthetic text" };
    const result = await gateway.stub.submitUserMessage({ ...gateway.access, ...action });
    expect(await read(gateway, "send_text", channel.channelId, action.clientMessageId)).toEqual({
      action, result: [201, { protocolVersion: 2, type: "message_accepted", ...result }],
    });
    expect((await gateway.stub.getStatus(gateway.access)).queuedMessageCount).toBe(1);
    expect(await read(gateway, "send_text", channel.channelId, "missing")).toEqual({ action: null, result: null });
    // Reply/media submissions share this table. A matching ID and visible text
    // alone must not let a different action fingerprint pass as send_text.
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec("UPDATE user_submissions SET content_hash='different-action' WHERE client_message_id=?", action.clientMessageId);
    });
    expect(await read(gateway, "send_text", channel.channelId, action.clientMessageId)).toEqual({ unknown: true });
    // A lost receipt with surviving data is not proof of a missing action.
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec("DELETE FROM user_submissions WHERE client_message_id=?", action.clientMessageId);
    });
    expect(await read(gateway, "send_text", channel.channelId, action.clientMessageId)).toEqual({ unknown: true });
  });

  it.each(["answer_prompt", "stop_run"] as const)("reads saved %s results; reserved, unknown and expired rows never mean absent", async (type) => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Control receipt" });
    const id = crypto.randomUUID();
    const action = type === "answer_prompt"
      ? { type, channelId: channel.channelId, answerId: id, promptId: "owned.prompt",
          promptMessageId: crypto.randomUUID(), optionId: "c1" }
      : { type, channelId: channel.channelId, clientActionId: id };
    const result = { ...action, protocolVersion: 2, gatewayId: gateway.gatewayId,
      type: type === "answer_prompt" ? "prompt_answer_accepted" : "stop_requested",
      state: type === "answer_prompt" ? "submitted" : "requested",
      ...(type === "answer_prompt" ? { bufferId: crypto.randomUUID(), eventId: crypto.randomUUID(), sequence: 7 } : {}),
    };
    expect(await read(gateway, type, channel.channelId, id)).toEqual({ action: null, result: null });
    // Synthetic SQL receipts pin the read seam, including states which normal
    // public calls cannot expose without a transport failure at a precise point.
    await runInDurableObject(gateway.stub, (_instance, state) => {
      const now = Date.now();
      if (type === "answer_prompt") {
        state.storage.sql.exec(`INSERT INTO app_prompt_answers
          (answer_id,prompt_id,channel_id,prompt_message_id,option_id,fingerprint_hash,fingerprint_key_version,
           device_id,device_generation,capability_revision,control_message_id,buffer_id,
           delivery_connection_nonces_json,state,result_json,created_at,expires_at,revision)
          VALUES (?,?,?,?,?,'synthetic',1,?,?,1,?,?,'[]','submitted',?,?,?,1)`,
          id, "owned.prompt", channel.channelId, result.promptMessageId!, "c1", crypto.randomUUID(),
          crypto.randomUUID(), crypto.randomUUID(), result.bufferId!, JSON.stringify(result), now, now + 60000);
      } else {
        state.storage.sql.exec(`INSERT INTO app_control_actions
          (client_action_id,fingerprint_hash,fingerprint_key_version,channel_id,device_id,device_generation,
           capability_revision,control_message_id,hermes_connection_nonce,state,result_json,created_at,expires_at)
          VALUES (?,'synthetic',1,?,?,?,1,?,?,'requested',?,?,?)`,
          id, channel.channelId, crypto.randomUUID(), crypto.randomUUID(), crypto.randomUUID(),
          crypto.randomUUID(), JSON.stringify(result), now, now + 60000);
      }
    });
    expect(await read(gateway, type, channel.channelId, id)).toEqual({ action, result: [202, result] });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      if (type === "answer_prompt") state.storage.sql.exec("UPDATE app_prompt_answers SET state='outcome_unknown' WHERE answer_id=?", id);
      else state.storage.sql.exec("UPDATE app_control_actions SET state='reserved',result_json=NULL WHERE client_action_id=?", id);
    });
    expect(await read(gateway, type, channel.channelId, id)).toEqual({ unknown: true });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      if (type === "answer_prompt") state.storage.sql.exec("UPDATE app_prompt_answers SET expires_at=0 WHERE answer_id=?", id);
      else state.storage.sql.exec("UPDATE app_control_actions SET expires_at=0 WHERE client_action_id=?", id);
    });
    expect(await read(gateway, type, channel.channelId, id)).toEqual({ unknown: true });
  });

  it("checks access even for a missing receipt", async () => {
    const gateway = await enrollGateway();
    await expect(runInDurableObject(gateway.stub, (instance, state) =>
      readStockActionReceipt(instance, state, { ...gateway.access, accountId: crypto.randomUUID() },
        "stop_run", "owned-channel", "missing", env))).rejects.toThrow();
  });

  it("requires the stock bearer and a read request", async () => {
    const fetch = (headers: HeadersInit = {}, method = "GET") => stockHarness.fetch(
      new Request("http://stock.test/__stock/action-receipt?gatewayId=gw-owned&channelId=c&type=stop_run&id=a", { headers, method }),
      { ...env, STOCK_INSTANCE_ID: "a".repeat(64) }, createExecutionContext());
    expect((await fetch()).status).toBe(401);
    expect((await fetch({ authorization: "Bearer stock-hermes-test-identity" }, "POST")).status).toBe(400);
  });
});
