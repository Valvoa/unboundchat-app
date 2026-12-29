// SPDX-License-Identifier: MIT
import { afterEach, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { createHash } from "node:crypto";
import { OpenClawAdapter, OpenClawClient, type AdapterOptions } from "../../src/openclaw";
import { displayText } from "../../src/openclaw/message";
import { FakeGateway } from "./fake-gateway";

const cleanup: (() => Promise<void>)[] = [];
afterEach(async () => { for (const close of cleanup.splice(0).reverse()) await close(); });
async function fixture(extra: Partial<AdapterOptions> = {}) {
  const base = join(import.meta.dir, ".tmp"); mkdirSync(base, { recursive: true });
  const dataDir = mkdtempSync(join(base, "mapping-")), gateway = new FakeGateway(), codes: string[] = [];
  const client = new OpenClawClient({ url: gateway.url, dataDir, log: e => codes.push(e.code), requestTimeoutMs: 150 });
  const adapter = new OpenClawAdapter({ client, dataDir, gatewayId: "gw-mapping", publish: () => {}, ...extra });
  cleanup.push(async () => { await adapter.close(); await gateway.close(); rmSync(dataDir, { recursive: true, force: true }); });
  await adapter.start();
  const settle = async () => { await Bun.sleep(15); await adapter.idle(); };
  return { adapter, gateway, client, codes, settle, dataDir };
}

test("core channel and app-created conversation IDs survive session creation and null title", async () => {
  const channelId = crypto.randomUUID(), h = await fixture({ channelId });
  expect(h.adapter.conversations()[0]!.channelId).toBe(channelId);
  const conversationId = crypto.randomUUID();
  const c = await h.adapter.create({ idempotencyKey: conversationId }, conversationId);
  expect(c.conversationId).toBe(conversationId); expect(c.threadId).toBe(conversationId);
  expect((await h.adapter.rename(conversationId, null)).title).toBeNull();
  expect(h.gateway.requests.filter(r => r.method === "sessions.patch").at(-1)!.params.label).toBeNull();
});

test("rich display keeps Markdown and app UI blocks, hides model reasoning and tool arguments", async () => {
  const h = await fixture();
  const content = "**Rich reply**\n```ui\n{\"type\":\"text\",\"text\":\"Hello\"}\n```";
  h.gateway.chat("agent:main:main", "rich", "final", 1, { message: { content: [{ type: "thinking", thinking: "PRIVATE_REASONING" }, { type: "toolCall", arguments: { secret: "PRIVATE_ARGS" } }], openclawDisplayContent: [{ type: "text", text: content }, { type: "widget", html: "PRIVATE_HTML" }] } });
  await h.settle();
  const d = h.adapter.deliveries()[0]!;
  expect(d.event.content).toBe(content); expect(d.event.metadata).toEqual({ version: 2, contentKind: "text", textFormat: "markdown" });
  expect(d.notify_class).toBe("final"); expect(d.preview).not.toContain('"type"');
  expect(h.codes).toContain("openclaw_rich_unmapped");
  expect(JSON.stringify(h.adapter.deliveries())).not.toContain("PRIVATE_");
  expect(displayText({ content: [{ type: "text", text: "a" }, { type: "text", text: "b" }] })).toBe("ab");
});

test("saved deliveries are copies with notification hints and exact approval review", async () => {
  const h = await fixture();
  const request = { sessionKey: "agent:main:main", command: "echo approved", cwd: "/workspace", allowedDecisions: ["allow-once", "deny"] };
  h.gateway.event("exec.approval.requested", { id: "review", request, expiresAtMs: Date.now() + 60000 });
  await h.settle();
  const delivery = h.adapter.deliveries()[0]!;
  expect(delivery.notify_class).toBe("needs_input");
  expect(h.adapter.reviewPrompt(delivery.event.messageId).action).toEqual({ method: "exec.approval.resolve", id: "review", request, decisions: ["allow-once", "deny"] });
  delivery.event.content = "mutated";
  expect(h.adapter.deliveries()[0]!.event.content).toBe(request.command);
  expect(h.adapter.deliveries(delivery.event.sequence)).toEqual([]);
});

test("Gateway replay fills an older approval's review without reopening its saved answer", async () => {
  const h = await fixture();
  const request = { id: "upgrade", request: { sessionKey: "agent:main:main", command: "echo exact" }, expiresAtMs: Date.now() + 60000 };
  h.gateway.approvals.push(request); h.gateway.event("exec.approval.requested", request); await h.settle();
  const prompt = h.adapter.events()[0]!;
  if (prompt.metadata.contentKind !== "prompt") throw Error("test_prompt_missing");
  const action = { type: "answer_prompt" as const, channelId: prompt.channelId, conversationId: prompt.conversationId, answerId: crypto.randomUUID(), promptMessageId: prompt.messageId, promptId: prompt.metadata.prompt.promptId, optionId: "once" };
  await h.adapter.submit(action); await h.adapter.close();
  const path = join(h.dataDir, "openclaw-state.json"), saved = JSON.parse(readFileSync(path, "utf8"));
  for (const approval of Object.values(saved.approvals) as any[]) delete approval.request;
  writeFileSync(path, JSON.stringify(saved));
  const client = new OpenClawClient(h.client.options), adapter = new OpenClawAdapter({ client, dataDir: h.dataDir, gatewayId: "gw-mapping", publish: () => {} });
  cleanup.push(() => adapter.close()); await adapter.start();
  expect((adapter.reviewPrompt(prompt.messageId).action as any).request.command).toBe("echo exact");
  await expect(adapter.submit({ ...action, answerId: crypto.randomUUID() })).rejects.toThrow("openclaw_action_unknown");
  expect(h.gateway.requests.filter(r => r.method === "exec.approval.resolve")).toHaveLength(1);
});

test("session changes import one chat per session and refresh its title", async () => {
  const h = await fixture();
  h.gateway.sessions.push({ key: "agent:other:main", agentId: "other", sessionId: "other-generation", displayName: "Other agent" });
  h.gateway.history.set("agent:other:main", [{ id: "other-user", role: "user", content: "Other question" }, { id: "other-answer", role: "assistant", content: "Other reply" }]);
  h.gateway.event("sessions.changed", {}); await h.settle();
  const c = h.adapter.conversations().find(c => c.title === "Other agent")!;
  expect(c).toBeDefined(); expect(h.adapter.conversations()).toHaveLength(2);
  expect(h.adapter.events().every(e => e.conversationId === c.conversationId)).toBe(true);
  h.gateway.sessions[1].displayName = "Renamed elsewhere";
  h.gateway.event("sessions.changed", {}); await h.settle();
  expect(h.adapter.conversations().find(v => v.conversationId === c.conversationId)!.title).toBe("Renamed elsewhere");
  expect(h.adapter.events()).toHaveLength(2);
  expect(h.codes).toContain("openclaw_import_ok");
});

test("history tool calls and reasoning cannot hide the later final answer of that run", async () => {
  const h = await fixture();
  h.gateway.history.set("agent:main:main", [
    { role: "assistant", content: [{ type: "thinking", thinking: "private" }], __openclaw: { id: "thinking", runId: "tools", seq: 1 } },
    { role: "assistant", stopReason: "toolUse", content: [{ type: "text", text: "Running a tool" }, { type: "toolCall", name: "exec", arguments: { command: "private" } }], __openclaw: { id: "tool-call", runId: "tools", seq: 2 } },
    { role: "toolResult", content: "private output", __openclaw: { id: "tool-result", runId: "tools", seq: 3 } },
    { role: "assistant", content: [{ type: "text", text: "Final answer" }], __openclaw: { id: "final", runId: "tools", seq: 4 } },
  ]);
  h.gateway.event("session.message", {}); await h.settle();
  expect(h.adapter.events().map(e => e.content)).toEqual(["Final answer"]);
  h.gateway.event("session.message", {}); await h.settle();
  expect(h.adapter.events()).toHaveLength(1);
});

test.each(["image", "input_image", "audio", "video", "attachment", "voice"])("%s block uses ordinary private media metadata once", async type => {
  const bytes = Buffer.from("media bytes"), mime = type === "attachment" ? "application/pdf" : type === "voice" ? "audio/mpeg" : type === "input_image" ? "image/png" : `${type}/${type === "image" ? "png" : type === "video" ? "mp4" : "mpeg"}`;
  const seen: any[] = [];
  const h = await fixture({ saveMedia: async input => {
    seen.push(input);
    return { version: 3, contentKind: "media", textFormat: "plain", media: { mediaId: crypto.randomUUID(), kind: input.kind, mime: input.mime, filename: input.filename, size: bytes.length, sha256: createHash("sha256").update(bytes).digest("hex") }, recipient: { deviceId: crypto.randomUUID(), deviceGeneration: crypto.randomUUID(), capabilityRevisionAtEvent: 1, responsibility: "media_required" } };
  } });
  const block = type === "attachment" || type === "voice" ? { type: "attachment", attachment: { mimeType: mime, kind: type === "voice" ? "audio" : "document", isVoiceNote: type === "voice", label: "proof", url: "/api/chat/media/outgoing/proof" } } : type === "input_image" ? { type, image_url: `data:${mime};base64,${bytes.toString("base64")}` } : { type, mimeType: mime, data: bytes.toString("base64") };
  h.gateway.chat("agent:main:main", "media", "final", 1, { message: { content: [{ type: "text", text: "Attached" }, block] } });
  await h.settle();
  expect(seen).toHaveLength(1); expect(seen[0].kind).toBe(type === "attachment" ? "document" : type === "input_image" ? "image" : type);
  const events = h.adapter.events(); expect(events).toHaveLength(2);
  expect(events[1]!.metadata.contentKind).toBe("media");
  expect(h.adapter.deliveries().map(d => d.notify_class)).toEqual(["final", "silent"]);
  h.gateway.history.set("agent:main:main", [{ id: "stored", runId: "media", role: "assistant", content: [{ type: "text", text: "Attached" }, block] }]);
  h.gateway.event("session.message", {}); await h.settle();
  expect(seen).toHaveLength(1); expect(h.adapter.events()).toHaveLength(2);
  expect(h.codes).toContain("openclaw_media_ok");
});

test("unsafe media, failed saves and failed runs log fixed codes without private data", async () => {
  const h = await fixture({ saveMedia: async () => { throw Error("PRIVATE_FAILURE"); } });
  h.gateway.chat("agent:main:main", "bad-media", "final", 1, { message: { content: [{ type: "image", url: "http://outside.invalid/PRIVATE_TICKET" }] } });
  await h.settle();
  expect(h.codes).toContain("openclaw_media_failed");
  expect(h.codes).toContain("openclaw_unsafe_artifact_url");
  expect(h.codes).toContain("openclaw_error_type_gateway");
  h.gateway.chat("agent:main:main", "save-failure", "final", 1, { message: { content: [{ type: "image", mimeType: "image/png", data: "YQ==" }] } });
  h.gateway.chat("agent:main:main", "failed", "error", 1, { errorMessage: "PRIVATE_ERROR" });
  h.gateway.chat("agent:main:main", "stopped", "aborted", 1);
  await h.settle();
  expect(h.codes.filter(c => c === "openclaw_media_failed")).toHaveLength(2);
  expect(h.codes).toContain("openclaw_error_type_native");
  expect(h.codes).toContain("openclaw_run_failed"); expect(h.codes).toContain("openclaw_run_aborted");
  // Text-less runs leave no empty text row: the app would refuse its page.
  expect(h.adapter.events().filter(e => e.metadata.contentKind === "text")).toEqual([]);
  expect(h.codes).toContain("openclaw_empty_text_skipped");
  expect(JSON.stringify(h.codes)).not.toContain("PRIVATE");
});

test("managed history URLs renew an artifact ticket instead of reusing a stale URL", async () => {
  const seen: any[] = [], artifact = crypto.randomUUID(), bytes = Buffer.from("fixture-media");
  const h = await fixture({ saveMedia: async input => {
    seen.push(input);
    return { version: 3, contentKind: "media", textFormat: "plain", media: { mediaId: crypto.randomUUID(), kind: input.kind, mime: input.mime, filename: input.filename, size: bytes.length, sha256: createHash("sha256").update(bytes).digest("hex") }, recipient: { deviceId: crypto.randomUUID(), deviceGeneration: crypto.randomUUID(), capabilityRevisionAtEvent: 1, responsibility: "media_required" } };
  } });
  h.gateway.chat("agent:main:main", "ticket", "final", 1, { message: { content: [{ type: "image", mimeType: "image/png", url: `/api/chat/media/outgoing/agent%3Amain%3Amain/${artifact}/full?mediaTicket=STALE_PRIVATE` }] } });
  await h.settle();
  expect(h.gateway.requests.find(r => r.method === "artifacts.download")!.params.artifactId).toBe(`artifact_managed_image_${artifact}`);
  expect(seen[0].source.bytes).toEqual(bytes);
  expect(JSON.stringify(h.adapter.events())).not.toContain("STALE_PRIVATE");
});

test("a media timeout stays unknown and is visible in the exported codes", async () => {
  const h = await fixture({ saveMedia: async () => { throw new DOMException("private", "TimeoutError"); } });
  h.gateway.chat("agent:main:main", "slow-media", "final", 1, { message: { content: [{ type: "image", mimeType: "image/png", data: "YQ==" }] } });
  await h.settle();
  expect(h.codes).toContain("openclaw_media_unknown"); expect(h.codes).toContain("openclaw_recovery_unknown");
  expect(h.codes).not.toContain("openclaw_media_failed");
  expect(JSON.stringify(h.codes)).not.toContain("private");
});

test("E2E media IDs pass unchanged into chat.send and app metadata", async () => {
  const bytes = Buffer.from("upload"), mediaId = "ab".repeat(16);
  const h = await fixture({ readUpload: async () => ({ bytes, mime: "text/plain", filename: "proof.txt", metadata: { version: 3, contentKind: "media", textFormat: "plain", media: { mediaId, kind: "document", mime: "text/plain", filename: "proof.txt", size: bytes.length, sha256: createHash("sha256").update(bytes).digest("hex") }, recipient: { deviceId: crypto.randomUUID(), deviceGeneration: crypto.randomUUID(), capabilityRevisionAtEvent: 1, responsibility: "media_required" } } }) });
  const c = h.adapter.conversations()[0]!;
  expect((await h.adapter.submit({ type: "send_media", channelId: c.channelId, conversationId: c.conversationId, clientMessageId: crypto.randomUUID(), mediaActionId: "cd".repeat(16), mediaId, mediaKind: "document", caption: "file" })).status).toBe(201);
  expect(h.adapter.events()[0]!.metadata).toMatchObject({ media: { mediaId } });
  expect(h.codes).toContain("openclaw_action_ok");
});


test.each(["error", "aborted"])("early %s with text creates one valid interrupted row without losing its marker", async state => {
  const h = await fixture();
  h.gateway.chat("agent:main:main", "early-terminal", state, 1, { deltaText: "private early text" });
  await h.settle();
  const events = h.adapter.events();
  expect(events).toHaveLength(2);
  expect(events.map(e => e.type)).toEqual(["message_created", "message_edited"]);
  expect(events[0]!.messageId).toBe(events[1]!.messageId);
  expect((events[0]!.metadata as { interrupted?: boolean }).interrupted).toBeUndefined();
  expect((events[1]!.metadata as { interrupted?: boolean }).interrupted).toBe(true);
  const saved = JSON.parse(readFileSync(join(h.dataDir, "openclaw-state.json"), "utf8"));
  expect(saved.deliveries.map((d: any) => d.event.type)).toEqual(["message_created", "message_edited"]);
  expect(h.codes).toContain(state === "error" ? "openclaw_run_failed" : "openclaw_run_aborted");
  h.gateway.chat("agent:main:main", "early-terminal", state, 1);
  await h.settle();
  expect(h.adapter.events()).toHaveLength(2);
});

test.each(["error", "aborted"])("early %s before any text ends the run without an empty row", async state => {
  const h = await fixture();
  h.gateway.chat("agent:main:main", "early-empty", state, 1);
  await h.settle();
  // The app refuses empty text and would fail the whole recovery page.
  expect(h.adapter.events()).toEqual([]);
  expect(h.adapter.updateBusy()).toBe(false);
  expect(h.codes).toContain("openclaw_empty_text_skipped");
  expect(h.codes).toContain(state === "error" ? "openclaw_run_failed" : "openclaw_run_aborted");
});


test.each(["error", "aborted"])("%s preserves a partial reply as an interrupted edit", async state => {
  const h = await fixture();
  h.gateway.chat("agent:main:main", "partial-terminal", "delta", 1, { deltaText: "private partial fixture" });
  await h.settle();
  h.gateway.chat("agent:main:main", "partial-terminal", state, 2);
  await h.settle();
  const events = h.adapter.events();
  expect(events).toHaveLength(2);
  expect(events[1]!.type).toBe("message_edited");
  expect(events[1]!.content).toBe("private partial fixture");
  expect((events[1]!.metadata as { interrupted?: boolean }).interrupted).toBe(true);
  expect(h.codes).toContain(state === "error" ? "openclaw_run_failed" : "openclaw_run_aborted");
});
