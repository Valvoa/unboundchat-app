// SPDX-License-Identifier: MIT
import { describe, expect, it } from "vitest";
import { isV3Contract } from "../src/conversation-protocol";
import { canonicalStockPromptOptions, isStockPromptAction, validatePromptSnapshot } from "../src/prompt-protocol";
import { conversationFixture, conversationRequest, textAction } from "./conversation-fixture";
import { connectStockFixtureHermes } from "./stock-fixture";

describe("stock Hermes translated prompt labels", () => {
  it.each([
    ["clarify", [{ id: "c0", label: "Keep child" }, { id: "other", label: "✏️ Other (type answer)" }], "other"],
    ["clarify", [{ id: "c0", label: "Zadrži" }, { id: "other", label: "✏️ Drugo (upišite odgovor)" }], "c0"],
    ["approval", [{ id: "once", label: "Dopusti jednom", style: "primary" }, { id: "deny", label: "Odbij", style: "danger" }], "once"],
    ["approval", [{ id: "once", label: "Dopusti jednom", style: "primary" }, { id: "session", label: "Dopusti sesiju" }, { id: "deny", label: "Odbij", style: "danger" }], "session"],
    ["approval", [{ id: "once", label: "Dopusti jednom", style: "primary" }, { id: "session", label: "Dopusti sesiju" }, { id: "always", label: "Uvijek dopusti" }, { id: "deny", label: "Odbij", style: "danger" }], "always"],
    ["approval", [{ id: "once", label: "Odobri jednom", style: "primary" }, { id: "always", label: "Uvijek odobri" }, { id: "cancel", label: "Odustani", style: "danger" }], "cancel"],
  ] as const)("projects a %s card and routes its answer by ID", async (kind, options, selected) => {
    const setup = await conversationFixture();
    const sent = textAction(setup.root.channelId);
    expect((await conversationRequest(setup, "actions", "POST", sent)).status).toBe(201);
    const hermes = await connectStockFixtureHermes(setup.gateway);
    try {
      hermes.send({ type: "hello", platform: "relay", botId: "" });
      await hermes.next();
      const inbound = await hermes.next() as { bufferId: string };
      hermes.send({ type: "inbound_ack", bufferId: inbound.bufferId });
      const requestId = crypto.randomUUID().replaceAll("-", "");
      const action = { op: "prompt", chat_id: setup.root.channelId, content: "Question",
        prompt_kind: kind, prompt_id: "a1b2c3.1234abcd", options, reply_to: null,
        metadata: { thread_id: sent.conversationId } };
      hermes.send({ type: "outbound", requestId, action });
      const response = await hermes.next() as { result: { success: boolean; message_id: string } };
      expect(response.result.success).toBe(true);
      const page = await (await conversationRequest(setup, "events", "GET", undefined, { after: "0" })).json() as {
        events: { messageId: string; metadata: { prompt?: { options: { id: string; label: string }[] } } }[];
      };
      expect(isV3Contract("EventPage", page)).toBe(true);
      const event = page.events.find(event => event.messageId === response.result.message_id)!;
      expect(event.metadata.prompt?.options.map(option => option.id)).toEqual(options.map(option => option.id));
      if (kind === "clarify") {
        expect(event.metadata.prompt?.options[0]?.label).toBe(options[0].label);
        expect(event.metadata.prompt?.options.at(-1)?.label).toBe("✏️ Other (type your answer)");
      }
      // Canonical display labels must not erase differences in the wire replay identity.
      hermes.send({ type: "outbound", requestId, action: { ...action,
        options: options.map((option, i) => i === options.length - 1 ? { ...option, label: "Changed" } : option) } });
      expect(await hermes.next()).toMatchObject({ result: { success: false } });
      const answer = await conversationRequest(setup, "actions", "POST", {
        type: "answer_prompt", channelId: setup.root.channelId, conversationId: sent.conversationId,
        answerId: crypto.randomUUID(), promptMessageId: response.result.message_id,
        promptId: action.prompt_id, optionId: selected,
      });
      expect(answer.status).toBe(202);
      expect(await hermes.next()).toMatchObject({ event: {
        source: { chat_id: setup.root.channelId, thread_id: sent.conversationId },
        prompt_response: { prompt_id: action.prompt_id, option_id: selected },
      } });
    } finally {
      hermes.close();
      await hermes.closed();
    }
  });

  it("keeps malformed forms, foreign owners and noncanonical app snapshots rejected", () => {
    const options = [{ id: "c0", label: "Choice" }, { id: "other", label: "✏️ Other (type answer)" }];
    const action = { op: "prompt", chat_id: "root", content: "Question", prompt_kind: "clarify",
      prompt_id: "a1b2c3.1234abcd", options, reply_to: null, metadata: { user_id: "owner" } };
    expect(isStockPromptAction(action, "owner")).toBe(true);
    for (const invalid of [
      [], options.slice(1), [...options].reverse(), [options[0], options[0]],
      [options[0], { ...options[1], label: "" }],
      [options[0], { ...options[1], label: "x".repeat(76) }],
      [options[0], { ...options[1], label: "\ud800" }],
      [options[0], { ...options[1], id: "unknown" }],
      [options[0], { ...options[1], style: "primary" }],
      [options[0], { ...options[1], extra: true }],
    ]) expect(canonicalStockPromptOptions("clarify", invalid)).toBeNull();
    expect(isStockPromptAction(action, "foreign")).toBe(false);
    expect(isStockPromptAction({ ...action, reply_to: "other-message" }, "owner")).toBe(false);
    expect(() => validatePromptSnapshot({ version: 1, body: action.content, promptId: action.prompt_id,
      kind: "clarify", options, state: "open", ownerEvidence: "matching", selectedOptionId: null })).toThrow("invalid_rich_payload");
  });
});
