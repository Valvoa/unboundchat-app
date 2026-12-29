// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { launch, until } from "./harness";
import { encryptedGateway } from "./encrypted-fixture";

test.skipIf(process.env.UNBOUND_OPENCLAW_LIVE !== "1")("one Allow Once executes or exposes the upstream denial at every approval delay", async () => {
  let toolCalls = 0, requestFailed = false;
  const results: { delay: number; reconnect: boolean; ran: boolean; requestFailed: boolean }[] = [];
  const h = await launch("approval-delay", 30, body => {
    const last = body.messages.at(-1);
    const match = last.role === "user" && body.tools?.some((t: any) => t.function?.name === "exec") && /DELAY_(\d+)/.exec(JSON.stringify(last.content));
    if (match) return { role: "assistant", content: null, tool_calls: [{ index: 0, id: `exec_${++toolCalls}`, type: "function", function: { name: "exec", arguments: JSON.stringify({ command: `/usr/bin/touch /tmp/approval-delay-${toolCalls}`, host: "gateway", ask: "always", awaitResults: true }) } }] };
    requestFailed ||= JSON.stringify(body.messages).includes("approval-request-failed");
    return { role: "assistant", content: "DONE" };
  }, false, 2, 300);
  let f: Awaited<ReturnType<typeof encryptedGateway>> | undefined;
  let phase = "startup";
  try {
    f = await encryptedGateway(h.url);
    const live = f;
    for (const [delay, reconnect] of [[2, false], [15, false], [29, false], [31, false], [45, false], [61, false], [121, false], [2, true]] as const) {
      requestFailed = false;
      const before = live.events().at(-1)?.sequence ?? 0;
      const resolves = h.flow.filter(e => e.step === "exec.approval.resolve").length;
      const conversationId = crypto.randomUUID();
      phase = `send_${delay}`;
      expect((await live.send({ type: "send_text", channelId: live.channel, conversationId, clientMessageId: crypto.randomUUID(), text: `DELAY_${delay}` })).operation).toBe("actions_result");
      phase = `prompt_${delay}`;
      await until(() => live.events().some(e => e.sequence > before && e.metadata.contentKind === "prompt" && e.metadata.prompt.state === "open"), 20000);
      const prompt = live.events().find(e => e.sequence > before && e.metadata.contentKind === "prompt" && e.metadata.prompt.state === "open");
      phase = `wait_${delay}`;
      await Bun.sleep(delay * 1000);
      if (reconnect) {
        const imports = live.core.logs(500).filter(line => JSON.parse(line).code === "openclaw_import_ok").length;
        h.drop();
        await until(() => live.core.logs(500).filter(line => JSON.parse(line).code === "openclaw_import_ok").length > imports, 20000);
      }
      phase = `answer_${delay}`;
      const answered = await live.send({ type: "answer_prompt", channelId: prompt.channelId, conversationId: prompt.conversationId, answerId: crypto.randomUUID(), promptId: prompt.metadata.prompt.promptId, promptMessageId: prompt.messageId, promptVersion: prompt.metadata.prompt.promptVersion, optionId: "once" });
      expect(answered.operation).toBe("actions_result");
      await until(() => live.events().some(e => e.sequence > before && e.direction === "hermes_to_app" && e.content === "DONE"), 20000);
      // Text can arrive in a delta before the run's terminal notification. Each
      // delay case must finish before the next case creates a session.
      await until(() => live.statuses().some(e => e.type === "transient_status_clear" && e.conversationId === conversationId), 20000);
      const ran = await h.exec(["sh", "-c", `if test -f /tmp/approval-delay-${toolCalls}; then echo ran; else echo absent; fi`]) === "ran\n";
      results.push({ delay, reconnect, ran, requestFailed });
      if (requestFailed) {
        await until(() => live.events().some(e => e.messageId === prompt.messageId && e.metadata.contentKind === "prompt" && e.metadata.prompt.state === "response_window_closed" && e.metadata.prompt.body.includes("approval-request-failed")), 70000);
        expect(live.core.logs(500).some(line => JSON.parse(line).code === "openclaw_approval_execution_failed")).toBe(true);
        expect(live.core.logs(500).some(line => JSON.parse(line).code === "openclaw_approval_repeat_absent")).toBe(true);
      }
      expect(ran).toBe(!requestFailed);
      console.log(`LIVE delay ${delay}s${reconnect ? " reconnect" : ""}: ${ran ? "executed" : "denial visible"}; approval-request-failed=${requestFailed}; resolves=${h.flow.filter(e => e.step === "exec.approval.resolve").length - resolves}`);
      expect(h.flow.filter(e => e.step === "exec.approval.resolve")).toHaveLength(resolves + 1);
      expect(live.events().filter(e => e.sequence > before && e.type === "message_created" && e.metadata.contentKind === "prompt")).toHaveLength(1);
    }
    expect(results).toHaveLength(8);
    expect(toolCalls).toBe(8);
    f.privacy();
  } catch (error) {
    console.log("LIVE delay diagnostics", JSON.stringify({ phase, ...f?.diagnostics() }));
    throw error;
  } finally { await f?.close(); await h.close(); }
}, 1000000);

test.skipIf(process.env.UNBOUND_OPENCLAW_LIVE !== "1")("an unrelated session race needs one Allow Once and no duplicate encrypted card", async () => {
  let toolCalls = 0, requestFailed = false;
  const h = await launch("approval-race", 8, body => {
    const last = body.messages.at(-1);
    const denied = JSON.stringify(body.messages).includes("approval-request-failed");
    requestFailed ||= denied;
    if ((last.role === "user" || denied && toolCalls === 1) && body.tools?.some((t: any) => t.function?.name === "exec")) return { role: "assistant", content: null, tool_calls: [{ index: 0, id: `exec_${++toolCalls}`, type: "function", function: { name: "exec", arguments: JSON.stringify({ command: "/usr/bin/touch /tmp/approval-race-proof", host: "gateway", ask: "on", awaitResults: true }) } }] };
    requestFailed ||= JSON.stringify(body.messages).includes("approval-request-failed");
    return { role: "assistant", content: "DONE" };
  }, false, 2);
  let f: Awaited<ReturnType<typeof encryptedGateway>> | undefined;
  try {
    f = await encryptedGateway(h.url);
    const live = f, conversationId = crypto.randomUUID();
    await live.send({ type: "send_text", channelId: live.channel, conversationId, clientMessageId: crypto.randomUUID(), text: "RACE" });
    await until(() => live.events().some(e => e.metadata.contentKind === "prompt" && e.metadata.prompt.state === "open"), 20000);
    const prompt = live.events().find(e => e.metadata.contentKind === "prompt" && e.metadata.prompt.state === "open");
    // Wait until registration has handed off to the real waitDecision, then
    // advance its global access revision without changing this run's authority.
    await Bun.sleep(2000);
    await h.exec(["openclaw", "gateway", "call", "sessions.create", "--params", "{}", "--json"]);
    const answered = await live.send({ type: "answer_prompt", channelId: prompt.channelId, conversationId: prompt.conversationId, answerId: crypto.randomUUID(), promptId: prompt.metadata.prompt.promptId, promptMessageId: prompt.messageId, promptVersion: prompt.metadata.prompt.promptVersion, optionId: "once" });
    expect(answered.operation).toBe("actions_result");
    await until(() => live.events().some(e => e.content === "DONE"), 20000);
    expect(requestFailed).toBe(true);
    expect(live.core.logs(500).some(line => JSON.parse(line).code === "openclaw_approval_repeat_honoured")).toBe(true);
    expect(await h.exec(["sh", "-c", "if test -f /tmp/approval-race-proof; then echo ran; else echo absent; fi"])).toBe("ran\n");
    expect(toolCalls).toBe(2);
    expect(h.flow.filter(e => e.step === "exec.approval.resolve")).toHaveLength(2);
    expect(live.events().filter(e => e.type === "message_created" && e.metadata.contentKind === "prompt")).toHaveLength(1);
    const latest = live.events().filter(e => e.messageId === prompt.messageId).at(-1);
    expect(latest.metadata.prompt.state).toBe("acknowledged");
    f.privacy();
    console.log("LIVE unrelated-session race: executed; one encrypted card; two resolves; repeat honoured: PASS");
  } finally { await f?.close(); await h.close(); }
}, 90000);
