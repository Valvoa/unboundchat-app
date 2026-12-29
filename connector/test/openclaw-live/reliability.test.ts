// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { launch, until } from "./harness";
import { encryptedGateway } from "./encrypted-fixture";

test.skipIf(process.env.UNBOUND_OPENCLAW_LIVE !== "1")("encrypted long reply settles and the app Stop action aborts before the next send", async () => {
  const answer = "Rain falls over the quiet city. ".repeat(200);
  let slowEntered = false;
  const h = await launch("reliability", 12, async body => {
    const input = JSON.stringify(body.messages.at(-1)?.content);
    if (!body.tools?.length) return { role: "assistant", content: "Live test" };
    if (input.includes("LONG")) return { role: "assistant", content: answer };
    if (input.includes("SLOW_TURN")) { slowEntered = true; await Bun.sleep(10000); return { role: "assistant", content: "SHOULD_BE_ABORTED" }; }
    return { role: "assistant", content: "PONG" };
  }, false, 2, 90, 128);
  let f: Awaited<ReturnType<typeof encryptedGateway>> | undefined;
  try {
    f = await encryptedGateway(h.url);
    const live = f, conversationId = crypto.randomUUID();
    const send = async (text: string) => {
      const action = { type: "send_text", channelId: live.channel, conversationId, clientMessageId: crypto.randomUUID(), text };
      expect((await live.send(action)).operation).toBe("actions_result");
      return action.clientMessageId;
    };
    await send("PONG");
    await until(() => live.events().some(e => e.direction === "hermes_to_app" && e.content === "PONG"));
    await send("LONG");
    await until(() => live.events().some(e => e.direction === "hermes_to_app" && e.content.length > 100 && e.content.length < answer.length && answer.startsWith(e.content)), 20000);
    await until(() => live.events().some(e => e.direction === "hermes_to_app" && e.content === answer), 20000);
    await until(() => live.statuses().at(-1)?.type === "transient_status_clear", 10000);
    console.log("LIVE encrypted 6200-character answer: PASS");
    const key = await send("SLOW_TURN");
    await until(() => h.runs.has(key), 10000);
    console.log("LIVE stop run admitted");
    await until(() => slowEntered, 10000);
    console.log("LIVE stop model entered");
    expect((await live.send({ type: "stop_run", channelId: live.channel, conversationId, clientActionId: crypto.randomUUID() })).operation).toBe("actions_result");
    await until(() => h.runStates.get(h.runs.get(key)!) === "aborted", 15000);
    expect(live.events().some(e => e.content === "SHOULD_BE_ABORTED")).toBe(false);
    await until(() => live.statuses().at(-1)?.type === "transient_status_clear", 10000);
    expect(live.events().some(e => e.metadata.interrupted === true)).toBe(true);
    const before = live.events().at(-1)?.sequence ?? 0;
    await send("NEXT");
    await until(() => live.events().some(e => e.sequence > before && e.content === "PONG"), 20000);
    console.log("LIVE encrypted Stop and next send: PASS");
    live.privacy();
  } catch (error) {
    console.log("LIVE reliability diagnostics", JSON.stringify({ flow: h.flow, errors: h.errors, codes: f?.core.logs(50).map(line => JSON.parse(line).code) }));
    throw error;
  } finally { await f?.close(); await h.close(); }
}, 180000);

test.skipIf(process.env.UNBOUND_OPENCLAW_LIVE !== "1")("first-message approval survives delayed auto-title without a model repeat", async () => {
  let toolCalls = 0, failed = false;
  const h = await launch("first-approval", 8, async body => {
    if (!body.tools?.length) { await Bun.sleep(5000); return { role: "assistant", content: "Live title" }; }
    if (body.messages.at(-1)?.role === "user") return { role: "assistant", content: null, tool_calls: [{ index: 0, id: `once_${++toolCalls}`, type: "function", function: { name: "exec", arguments: JSON.stringify({ command: "/usr/bin/touch /tmp/first-approval-proof", host: "gateway", ask: "always", awaitResults: true }) } }] };
    failed ||= JSON.stringify(body.messages).includes("approval-request-failed");
    return { role: "assistant", content: "DONE" };
  }, false, 2);
  let f: Awaited<ReturnType<typeof encryptedGateway>> | undefined;
  try {
    f = await encryptedGateway(h.url);
    const live = f, conversationId = crypto.randomUUID();
    await live.send({ type: "send_text", channelId: live.channel, conversationId, clientMessageId: crypto.randomUUID(), text: "FIRST_APPROVAL" });
    await until(() => live.events().some(e => e.metadata.contentKind === "prompt" && e.metadata.prompt.state === "open"), 20000);
    const prompt = live.events().find(e => e.metadata.contentKind === "prompt" && e.metadata.prompt.state === "open");
    await Bun.sleep(10000);
    const result = await live.send({ type: "answer_prompt", channelId: live.channel, conversationId, answerId: crypto.randomUUID(), promptMessageId: prompt.messageId, promptId: prompt.metadata.prompt.promptId, promptVersion: prompt.metadata.prompt.promptVersion, optionId: "once" });
    expect(result.operation).toBe("actions_result");
    await until(() => live.events().some(e => e.content === "DONE"), 20000);
    expect(failed).toBe(false);
    expect(await h.exec(["sh", "-c", "test ! -f /tmp/first-approval-proof || echo ran"])).toBe("ran\n");
    expect(toolCalls).toBe(1);
    expect(h.flow.filter(e => e.step === "exec.approval.resolve")).toHaveLength(1);
    live.privacy();
    console.log("LIVE first-message one Allow Once without repeat: PASS");
  } finally { await f?.close(); await h.close(); }
}, 180000);
