// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { join } from "node:path";
import { createHash } from "node:crypto";
import { DeliveryStore } from "../../src/core/store";
import { MediaService } from "../../src/core/media";
import { OpenClawAdapter, OpenClawClient } from "../../src/openclaw";
import { bootstrap, launch, until } from "./harness";

test.skipIf(process.env.UNBOUND_OPENCLAW_LIVE !== "1")("pinned 2026.10.5 real Gateway flows", async () => {
  const h = await launch();
  const notices: string[] = [], logs: string[] = [];
  const frames: { event: string; payload?: any }[] = [];
  const deliveries: any[] = [];
  let phase = "pairing";
  const mediaStore = new DeliveryStore(join(h.dataDir, "media-core"));
  const binding = mediaStore.createBinding("live-openclaw").binding.id;
  const media = new MediaService(mediaStore), received: Uint8Array[] = [];
  const recipient = { deviceId: crypto.randomUUID(), deviceGeneration: crypto.randomUUID(), capabilityRevisionAtEvent: 1, responsibility: "media_required" as const };
  const client = new OpenClawClient({ url: h.url, dataDir: join(h.dataDir, "client"), bootstrapToken: bootstrap, reconnectMinMs: 200, reconnectMaxMs: 1000, operatorNotice: value => notices.push(value), log: event => logs.push(event.code) });
  const adapter = new OpenClawAdapter({ client, dataDir: join(h.dataDir, "adapter"), gatewayId: "gw-live", publish: delivery => deliveries.push(delivery), saveMedia: async input => {
    const bytes = "bytes" in input.source ? input.source.bytes : new Uint8Array(await (await fetch(input.source.url, { redirect: "error", signal: AbortSignal.timeout(20000) })).arrayBuffer());
    const saved = await media.uploadStock(binding, new Request("http://127.0.0.1/live-media", { method: "POST", headers: { "content-type": input.mime, "content-length": String(bytes.length), "x-media-filename": input.filename }, body: Buffer.from(bytes) }));
    const { id } = await saved.json() as { id: string };
    received.push(bytes);
    return { version: 3, contentKind: "media", textFormat: "plain", media: { ...media.descriptor(media.get(id, binding)), kind: input.kind }, recipient };
  } });
  client.onEvent(event => frames.push(event));
  try {
    const started = adapter.start();
    let startupError: unknown;
    void started.catch(error => { startupError = error; });
    // The CLI is the human owner here; the sidecar never grants itself scopes.
    await until(() => { if (startupError) throw startupError; return notices.length > 0; });
    const pending = JSON.parse(await h.exec(["openclaw", "devices", "list", "--json"]));
    expect(pending.pending.some((p: any) => p.deviceId === client.identity.id)).toBe(true);
    const request = pending.pending.find((p: any) => p.deviceId === client.identity.id);
    await h.exec(["openclaw", "devices", "approve", request.requestId, "--json"]);
    await started;
    expect((await client.start()).server.version).toBe("2026.10.5");
    console.log("LIVE pairing: PASS");
    phase = "session_create";
    const conversation = await adapter.create({ label: "p8 live", idempotencyKey: crypto.randomUUID() });
    console.log("LIVE session create: PASS");
    const rows: any = await client.request("sessions.list", {});
    const sessionKey = rows.sessions.find((row: any) => row.label === "p8 live")?.key;
    expect(typeof sessionKey).toBe("string");
    const send = (text: string) => ({ type: "send_text" as const, channelId: conversation.channelId, conversationId: conversation.conversationId, clientMessageId: crypto.randomUUID(), text });
    const sent = send("Reply with exactly P8_RECONNECT_OK. Do not use tools.");
    phase = "reconnect";
    h.dropNextSendAck();
    await expect(adapter.submit(sent)).rejects.toThrow("openclaw_action_unknown");
    await until(() => logs.filter(code => code === "openclaw_connected").length >= 2);
    await until(() => deliveries.some(d => d.notify_class === "final" && d.event.content.includes("P8_RECONNECT_OK")));
    // A lost receipt stays unknown. History proves delivery; do not resubmit.
    await expect(adapter.submit(sent)).rejects.toThrow("openclaw_action_unknown");
    let history = await adapter.history(conversation.conversationId);
    expect(history.messages.filter((m: any) => m.role === "user" && m.__openclaw?.idempotencyKey === `${sent.clientMessageId}:user`)).toHaveLength(1);
    expect(adapter.events().filter(e => e.direction === "app_to_hermes" && e.messageId === sent.clientMessageId)).toHaveLength(1);
    expect(adapter.events().filter(e => e.type === "message_created" && e.direction === "app_to_hermes")).toHaveLength(1);
    expect(new Set(adapter.events().filter(e => e.direction === "hermes_to_app").map(e => e.messageId)).size).toBe(1);
    console.log("LIVE dropped send and reconnect: PASS");
    phase = "history";

    // Miss an entire committed reply, then recover it only through history.
    const before = adapter.events().at(-1)!.sequence;
    const historyRun = crypto.randomUUID();
    const historyAdmission: any = await client.request("chat.send", { sessionKey, message: "Reply with exactly P8_HISTORY_OK. Do not use tools.", idempotencyKey: historyRun });
    const connections = logs.filter(code => code === "openclaw_connected").length;
    h.pause();
    await until(async () => {
      const result = JSON.parse(await h.exec(["openclaw", "gateway", "call", "chat.history", "--params", JSON.stringify({ sessionKey }), "--json"]));
      return result.messages.some((m: any) => m.role === "assistant" && JSON.stringify(m.content).includes("P8_HISTORY_OK"));
    });
    expect(frames.some(e => e.event === "chat" && e.payload.runId === historyAdmission.runId && e.payload.state === "final")).toBe(false);
    h.resume();
    await until(() => logs.filter(code => code === "openclaw_connected").length > connections);
    await until(() => adapter.events(before).some(e => e.direction === "hermes_to_app" && e.content.includes("P8_HISTORY_OK")));
    const caughtUpConnections = logs.filter(code => code === "openclaw_connected").length;
    h.drop();
    await until(() => logs.filter(code => code === "openclaw_connected").length > caughtUpConnections);
    await adapter.idle();
    expect(new Set(adapter.events(before).filter(e => e.direction === "hermes_to_app" && e.content.includes("P8_HISTORY_OK")).map(e => e.messageId)).size).toBe(1);
    console.log("LIVE history catch-up: PASS");
    phase = "exec";

    const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNQ6lgFAAIkAVU2xTHUAAAAAElFTkSuQmCC";
    const script = `const fs=require("node:fs");fs.appendFileSync("/home/node/workspace/once.txt","once\\n");fs.writeFileSync("/home/node/workspace/proof.png",Buffer.from("${png}","base64"))`;
    await h.exec(["node", "-e", `require("node:fs").writeFileSync("/home/node/workspace/proof-script.cjs",${JSON.stringify(script)})`]);
    // 2026.10.5 can bind a concrete script file; inline node -e is refused.
    const exec = "node /home/node/workspace/proof-script.cjs";
    const toolAction = send(`Use exec exactly once with this exact command: ${exec}\nDo not change the command. Wait for approval. Then reply with MEDIA:/home/node/workspace/proof.png on its own line.`);
    await adapter.submit(toolAction);
    await until(() => adapter.events().some(e => e.metadata.contentKind === "prompt" && e.metadata.prompt.state === "open"));
    const prompt = adapter.events().find(e => e.metadata.contentKind === "prompt" && e.metadata.prompt.state === "open")!;
    expect(prompt.content).toBe(exec);
    if (prompt.metadata.contentKind !== "prompt") throw new Error("live_prompt_missing");
    const answer = { type: "answer_prompt" as const, channelId: prompt.channelId, conversationId: prompt.conversationId, answerId: crypto.randomUUID(), promptMessageId: prompt.messageId, promptId: prompt.metadata.prompt.promptId, optionId: "once" };
    await Promise.all([adapter.submit(answer), adapter.submit(answer)]);
    await until(async () => (await h.exec(["sh", "-c", "test ! -s /home/node/workspace/proof.png || echo ran"])).includes("ran"));
    expect(await h.exec(["cat", "/home/node/workspace/once.txt"])).toBe("once\n");
    expect(h.flow.filter(f => f.step === "exec.approval.resolve")).toHaveLength(1);
    console.log("LIVE exec approval and once-only tool: PASS");
    phase = "media";
    let artifacts: any;
    await until(async () => {
      artifacts = await client.request("artifacts.list", { sessionKey, type: "image", limit: 4 });
      return artifacts.artifacts.length > 0;
    });
    const downloaded = await adapter.download(conversation.conversationId, artifacts.artifacts[0].id);
    let bytes: Uint8Array;
    if ("bytes" in downloaded) bytes = downloaded.bytes;
    else {
      expect(new URL(downloaded.url).origin).toBe(h.url.replace("ws:", "http:"));
      let response: Response;
      try { response = await fetch(downloaded.url, { redirect: "error", signal: AbortSignal.timeout(20000) }); }
      catch (error) { throw new Error("live_media_fetch_unknown"); }
      expect(response.status).toBe(200);
      bytes = new Uint8Array(await response.arrayBuffer());
    }
    expect(Buffer.from(bytes).equals(Buffer.from(png, "base64"))).toBe(true);
    await until(() => adapter.events().some(e => e.metadata.contentKind === "media"));
    expect(received.some(value => createHash("sha256").update(value).digest("hex") === createHash("sha256").update(Buffer.from(png, "base64")).digest("hex"))).toBe(true);
    expect(adapter.events().some(e => e.metadata.contentKind === "media" && e.metadata.media.kind === "image")).toBe(true);
    console.log("LIVE agent artifact download: PASS");
    phase = "abort";

    const abort = send("Print a numbered list from 1 to 20000. Do not use tools.");
    await adapter.submit(abort);
    const abortRun = h.runs.get(abort.clientMessageId)!;
    expect(typeof abortRun).toBe("string");
    const active = (page: any) => page.inFlightRun?.runId === abortRun || page.sessionInfo?.activeRunIds?.includes(abortRun) === true;
    await until(async () => active(await client.request("chat.history", { sessionKey })));
    const stopped: any = await adapter.stopRun(conversation.conversationId, abortRun);
    expect(stopped.aborted).toBe(true);
    await until(async () => !active(await client.request("chat.history", { sessionKey })));
    expect(frames.some(e => e.event === "chat" && e.payload.runId === abortRun && e.payload.state === "final")).toBe(false);
    console.log("LIVE chat.abort: PASS");
    phase = "cron_live";

    // Scheduling is owner/admin work, done by the CLI; the sidecar stays at
    // read/write/approvals scope and only receives the scheduled result.
    const job = { name: "p8live once", sessionKey, sessionTarget: "current", wakeMode: "now", schedule: { kind: "at", at: new Date(Date.now() + 10000).toISOString() }, payload: { kind: "agentTurn", message: "Reply with exactly P8_CRON_OK. Do not use tools." }, delivery: { mode: "announce" }, deleteAfterRun: true };
    await h.exec(["openclaw", "gateway", "call", "cron.add", "--params", JSON.stringify(job), "--json"]);
    await until(() => adapter.events().some(e => e.direction === "hermes_to_app" && e.content.includes("P8_CRON_OK")), 120000);
    expect(adapter.events().find(e => e.direction === "hermes_to_app" && e.content.includes("P8_CRON_OK"))!.conversation.origin).toBe("cron");
    phase = "cron_history";
    await until(async () => {
      history = await adapter.history(conversation.conversationId);
      return history.messages.some((m: any) => m.role === "assistant" && JSON.stringify(m.content).includes("P8_CRON_OK"));
    });
    expect(history.messages.some((m: any) => JSON.stringify(m.content).includes("P8_CRON_OK"))).toBe(true);
    expect(frames.some(e => e.event === "chat" && e.payload.runId === abortRun && e.payload.state === "final")).toBe(false);
    expect(history.messages.filter((m: any) => m.role === "assistant" && m.__openclaw?.runId === abortRun).every((m: any) => m.__openclaw?.aborted === true || m.stopReason === "aborted")).toBe(true);
    console.log("LIVE scheduled reply: PASS");
    expect(await h.exec(["cat", "/home/node/workspace/once.txt"])).toBe("once\n");
    expect(h.flow.filter(f => f.step === "exec.approval.resolve")).toHaveLength(1);
    expect(h.calls()).toBeLessThan(60);
    console.log(`LIVE complete: 7 flows PASS; ${h.calls()} offline model calls`);
  } catch (error) {
    if (error instanceof Error) console.log(error.stack?.split("\n").filter(line => line.includes("live.test.ts")).join("\n"));
    console.log(`LIVE check failed: ${error instanceof Error ? error.name : "live_error"}`);
    console.log(`LIVE phase: ${phase}; model outcomes: ${h.modelOutcomes.join(",")}`);
    console.log(`LIVE chat counts: final=${frames.filter(e => e.event === "chat" && e.payload?.state === "final").length}, error=${frames.filter(e => e.event === "chat" && e.payload?.state === "error").length}, cron_match=${frames.filter(e => e.event === "chat" && JSON.stringify(e.payload?.message ?? {}).includes("P8_CRON_OK")).length}`);
    try {
      const jobs = JSON.parse(await h.exec(["openclaw", "gateway", "call", "cron.list", "--params", '{"includeDisabled":true}', "--json"]));
      console.log(`LIVE cron states: ${(jobs.jobs ?? []).map((j: any) => ["ok", "error", "skipped"].includes(j.state?.lastRunStatus) ? j.state.lastRunStatus : "unknown").join(",")}`);
    } catch (diagnosticError) { console.log("LIVE cron diagnostic: unavailable"); }
    console.log(`LIVE codes: ${logs.slice(-20).join(",")}; RPC codes: ${h.errors.slice(-10).join(",")}`);
    throw error;
  } finally {
    console.log(`LIVE offline model calls: ${h.calls()}`);
    await adapter.close(); mediaStore.close(); await h.close();
  }
}, 600000);
