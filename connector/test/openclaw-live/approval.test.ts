// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { launch, until } from "./harness";
import { encryptedGateway } from "./encrypted-fixture";

test.skipIf(process.env.UNBOUND_OPENCLAW_LIVE !== "1")("one encrypted Allow Once executes on the real Gateway; Deny does not", async () => {
  let toolCalls = 0;
  const h = await launch("approval", 12, body => {
    const last = body.messages.at(-1), input = JSON.stringify(last.content);
    if (last.role === "user" && body.tools?.some((t: any) => t.function?.name === "exec") && /\b(ALLOW|DENY|REFUSE)\b/.test(input)) {
      const path = /\bALLOW\b/.test(input) ? "/tmp/approval-allow-proof" : /\bREFUSE\b/.test(input) ? "/tmp/approval-refuse-proof" : "/tmp/approval-deny-proof";
      return { role: "assistant", content: null, tool_calls: [{ index: 0, id: `exec_${++toolCalls}`, type: "function", function: { name: "exec", arguments: JSON.stringify({ command: `/usr/bin/touch ${path}`, host: "gateway", ask: "on", awaitResults: true }) } }] };
    }
    return { role: "assistant", content: "DONE" };
  }, false, 2);
  let f: Awaited<ReturnType<typeof encryptedGateway>> | undefined;
  try {
    f = await encryptedGateway(h.url);
    const live = f, conversationId = crypto.randomUUID();
    // Match QA: a connector-created dashboard session, with ask:on from the tool call.
    for (const [text, optionId] of [["ALLOW", "once"], ["DENY", "deny"]] as const) {
      const before = live.events().at(-1)?.sequence ?? 0;
      const resolves = h.flow.filter(e => e.step === "exec.approval.resolve").length;
      const sent = await live.send({ type: "send_text", channelId: live.channel, conversationId, clientMessageId: crypto.randomUUID(), text });
      expect(sent.operation).toBe("actions_result");
      await until(() => live.events().some(e => e.sequence > before && e.metadata.contentKind === "prompt" && e.metadata.prompt.state === "open"), 20000);
      const prompt = live.events().find(e => e.sequence > before && e.metadata.contentKind === "prompt" && e.metadata.prompt.state === "open");
      const choice = optionId === "deny" ? prompt.metadata.prompt.options.find((o: any) => o.style === "danger").id : optionId;
      if (text === "ALLOW") {
        await h.exec(["openclaw", "approvals", "pending", "--json"]);
        await Bun.sleep(35000);
      }
      // Exactly one signed/encrypted app answer through production dispatch.
      const answered = await live.send({ type: "answer_prompt", channelId: prompt.channelId, conversationId: prompt.conversationId, answerId: crypto.randomUUID(), promptId: prompt.metadata.prompt.promptId, promptMessageId: prompt.messageId, promptVersion: prompt.metadata.prompt.promptVersion, optionId: choice });
      expect(answered.operation).toBe("actions_result");
      await until(() => live.events().some(e => e.sequence > before && e.direction === "hermes_to_app" && e.content === "DONE"), 20000);
      expect(await h.exec(["sh", "-c", `if test -f /tmp/approval-${text === "ALLOW" ? "allow" : "deny"}-proof; then echo ran; else echo absent; fi`])).toBe(text === "ALLOW" ? "ran\n" : "absent\n");
      expect(live.events().filter(e => e.sequence > before && e.type === "message_created" && e.metadata.contentKind === "prompt")).toHaveLength(1);
      const pending = JSON.parse(await h.exec(["openclaw", "approvals", "pending", "--json"]));
      expect(pending.approvals).toEqual([]);
      expect(h.flow.filter(e => e.step === "exec.approval.resolve")).toHaveLength(resolves + 1);
      console.log(`LIVE single encrypted ${text === "ALLOW" ? "Allow Once" : "Deny"}: PASS`);
    }
    // Another reviewer closes the request while this phone misses the event.
    // The real resolve RPC must reject the stale card and the app must see it.
    const beforeRefusal = live.events().at(-1)?.sequence ?? 0;
    await live.send({ type: "send_text", channelId: live.channel, conversationId, clientMessageId: crypto.randomUUID(), text: "REFUSE" });
    await until(() => live.events().some(e => e.sequence > beforeRefusal && e.metadata.contentKind === "prompt" && e.metadata.prompt.state === "open"), 20000);
    const stale = live.events().find(e => e.sequence > beforeRefusal && e.metadata.contentKind === "prompt" && e.metadata.prompt.state === "open");
    const pending = JSON.parse(await h.exec(["openclaw", "approvals", "pending", "--json"]));
    h.dropNextApprovalResolution();
    await h.exec(["openclaw", "approvals", "resolve", pending.approvals[0].id, "deny", "--json"]);
    const refused = await live.send({ type: "answer_prompt", channelId: stale.channelId, conversationId: stale.conversationId, answerId: crypto.randomUUID(), promptId: stale.metadata.prompt.promptId, promptMessageId: stale.messageId, promptVersion: stale.metadata.prompt.promptVersion, optionId: "once" });
    expect(refused.operation).toBe("error");
    expect(refused.body.code).toBe("openclaw_rpc_rejected");
    expect(live.core.logs(100).some(line => JSON.parse(line).code === "openclaw_rpc_invalid_request")).toBe(true);
    expect(live.core.logs(100).some(line => JSON.parse(line).code === "openclaw_approval_resolve_failed")).toBe(true);
    expect(await h.exec(["sh", "-c", "if test -f /tmp/approval-refuse-proof; then echo ran; else echo absent; fi"])).toBe("absent\n");
    console.log("LIVE real Gateway refusal reaches encrypted app: PASS");
    expect(toolCalls).toBe(3);
    f.privacy();
  } catch (error) {
    console.log(`LIVE approval RPC codes: ${h.errors.slice(-10).join(",")}; model: ${h.modelOutcomes.join(",")}`);
    if (f) console.log(`LIVE approval connector codes: ${f.core.logs(30).map(line => JSON.parse(line).code).join(",")}`);
    throw error;
  } finally { await f?.close(); await h.close(); }
}, 180000);
