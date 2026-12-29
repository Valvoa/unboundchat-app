// SPDX-License-Identifier: MIT
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { join } from "node:path";
import { connect } from "node:net";
import type { ServerWebSocket } from "bun";
import { offlineModel } from "./model";

const image = "localhost/openclaw:2026.10.5";
export const bootstrap = "p8live-isolated-test-token";

export async function command(args: string[]) {
  const proc = Bun.spawn(args, { stdout: "pipe", stderr: "pipe" });
  const [out, err, code] = await Promise.all([new Response(proc.stdout).text(), new Response(proc.stderr).text(), proc.exited]);
  if (code !== 0) throw new Error(`live_command_failed:${args[0]}:${code}:${err.slice(0, 1000)}`);
  return out;
}
export async function until(check: () => boolean | Promise<boolean>, timeout = 90000) {
  const end = Date.now() + timeout;
  while (!await check()) {
    if (Date.now() > end) throw new Error("live_wait_timeout");
    await Bun.sleep(100);
  }
}

/** No container network, no host workspace mount, no upstream changes. The
 * broker accepts only local scripted chat completions, at most 50 calls. */
export type ModelReply = (body: any) => Record<string, unknown> | Promise<Record<string, unknown>>;
export async function launch(prefix = "p8map", callLimit = 50, modelReply: ModelReply = offlineModel, requirePairing = true, cpus?: number, agentTimeoutSeconds = 90, streamChunkSize?: number) {
  if (!/^[a-z0-9-]+$/.test(prefix)) throw new Error("live_container_prefix_invalid");
  if (!Number.isSafeInteger(callLimit) || callLimit < 1 || callLimit > 50) throw new Error("live_model_budget_invalid");
  const name = `${prefix}-${process.pid}-${crypto.randomUUID().slice(0, 8)}`;
  const base = join(import.meta.dir, ".tmp"); mkdirSync(base, { recursive: true, mode: 0o700 });
  const dataDir = mkdtempSync(join(base, "live-"));
  const sockets = new Map<string, ServerWebSocket<{ id: string }>>();
  const media = new Map<string, (response: Response) => void>();
  let calls = 0, bridge: ReturnType<typeof Bun.spawn> | undefined;
  let ready = false, stopped = false, paused = false, dropSendAck = false, dropApprovalResolved = false;
  const lostAcks = new Set<string>();
  const methods = new Map<string, string>();
  const sendKeys = new Map<string, string>();
  const runs = new Map<string, string>();
  const runStates = new Map<string, string>();
  const executing = new Set<string>();
  const aborted = new Set<string>();
  const flow: Record<string, string | number | boolean>[] = [];
  const errors: string[] = [];
  const modelOutcomes: string[] = [];
  const opened = new Set<string>();
  const write = (value: unknown) => {
    if (stopped) return;
    if (bridge && typeof bridge.stdin === "object" && bridge.stdin) bridge.stdin.write(`${JSON.stringify(value)}\n`);
  };
  const server = Bun.serve<{ id: string }>({
    hostname: "127.0.0.1", port: 0,
    fetch(req, server) {
      const url = new URL(req.url);
      if (req.method === "GET" && (url.pathname.startsWith("/api/chat/media/outgoing/") || url.pathname.startsWith("/api/artifacts/download/"))) {
        return new Promise<Response>(resolve => {
          const id = crypto.randomUUID(); media.set(id, resolve);
          write({ type: "media", id, path: url.pathname + url.search });
        });
      }
      return server.upgrade(req, { data: { id: crypto.randomUUID() } }) ? undefined : new Response(null, { status: 404 });
    },
    websocket: {
      open(ws) { sockets.set(ws.data.id, ws); if (!paused) { opened.add(ws.data.id); write({ type: "open", id: ws.data.id }); } },
      message(ws, message) {
        const frame = JSON.parse(String(message));
        if (frame.type === "req") methods.set(frame.id, frame.method);
        if (["chat.send", "sessions.abort", "exec.approval.resolve"].includes(frame.method)) flow.push({ step: frame.method, at: Date.now() });
        if (frame.method === "chat.send") {
          sendKeys.set(frame.id, frame.params.idempotencyKey);
        }
        if (dropSendAck && frame.method === "chat.send") { lostAcks.add(frame.id); dropSendAck = false; }
        write({ type: "frame", id: ws.data.id, data: String(message) });
      },
      close(ws) { sockets.delete(ws.data.id); opened.delete(ws.data.id); write({ type: "close", id: ws.data.id }); },
    },
  });
  const close = async () => {
    stopped = true;
    for (const resolve of media.values()) resolve(new Response(null, { status: 503 }));
    media.clear();
    if (bridge) bridge.kill("SIGKILL");
    await command(["podman", "rm", "-f", "--ignore", "--time=0", name]);
    for (const ws of sockets.values()) ws.terminate();
    console.log("LIVE cleanup container: removed");
    // Bun 1.3 can leave stop() waiting for already dropped WS contexts. Check
    // that the listening port is closed instead of waiting on those contexts.
    const port = server.port!;
    void server.stop(true);
    server.unref();
    await new Promise<void>((resolve, reject) => {
      const socket = connect(port, "127.0.0.1");
      socket.once("connect", () => { socket.destroy(); reject(new Error("live_listener_still_open")); });
      socket.once("error", error => { if ((error as NodeJS.ErrnoException).code === "ECONNREFUSED") resolve(); else reject(error); });
    });
    console.log("LIVE cleanup listener: stopped");
    if (bridge) await bridge.exited;
    console.log("LIVE cleanup bridge: stopped");
    rmSync(dataDir, { recursive: true, force: true });
  };
  try {
    await command(["podman", "run", "-d", "--pull=never", "--name", name, "--network=none", "--cap-drop=all", "--security-opt=no-new-privileges", ...(cpus ? ["--cpus", String(cpus)] : []), image, "sleep", "infinity"]);
    const config = {
      gateway: { mode: "local", bind: "loopback", auth: { mode: "token", token: bootstrap }, controlUi: { enabled: false, allowedOrigins: ["http://p8live.local"] }, nodes: { pairing: { autoApproveLocal: false, sshVerify: false } } },
      discovery: { mdns: { mode: "off" } },
      update: { checkOnStart: false },
      agents: { defaults: { model: { primary: "p8live/openai/gpt-4o-mini" }, workspace: "/home/node/workspace", skipBootstrap: true, heartbeat: { every: "0m" }, timeoutSeconds: agentTimeoutSeconds } },
      models: { mode: "replace", providers: { p8live: { baseUrl: "http://127.0.0.1:18080/v1", apiKey: "p8live-broker", api: "openai-completions", models: [{ id: "openai/gpt-4o-mini", name: "Live test", reasoning: false, input: ["text"], contextWindow: 128000, maxTokens: 1024 }] } } },
      tools: { allow: ["exec", "read", "write"], exec: { host: "gateway", mode: "ask", notifyOnExit: false }, elevated: { enabled: false } },
      plugins: { allow: [] },
      logging: { level: "silent", consoleLevel: "silent" },
    };
    await command(["podman", "exec", name, "sh", "-c", "mkdir -p /home/node/.openclaw /home/node/workspace"]);
    const put = async (path: string, contents: string) => {
      const p = Bun.spawn(["podman", "exec", "-i", name, "sh", "-c", `umask 077; cat > ${path}`], { stdin: "pipe", stdout: "ignore", stderr: "pipe" });
      p.stdin.write(contents); p.stdin.end();
      if (await p.exited !== 0) throw new Error("live_container_write_failed");
    };
    await put("/home/node/.openclaw/openclaw.json", JSON.stringify(config));
    await put("/home/node/bridge.mjs", (await Bun.file(join(import.meta.dir, "bridge.mjs")).text()).replace('headers: { Origin: "http://p8live.local" }', requirePairing ? 'headers: { Origin: "http://p8live.local" }' : 'headers: {}'));
    bridge = Bun.spawn(["podman", "exec", "-i", name, "node", "/home/node/bridge.mjs"], { stdin: "pipe", stdout: "pipe", stderr: "ignore" });
    const forward = async (p: any) => {
      try {
        const body = JSON.parse(Buffer.from(p.body, "base64").toString());
        if (p.path !== "/v1/chat/completions" || body.model !== "openai/gpt-4o-mini" || calls >= callLimit) throw new Error("live_model_policy_denied");
        calls++;
        if (modelReply) {
          const message = await modelReply(body);
          const finish = message.tool_calls ? "tool_calls" : "stop";
          if (body.stream && streamChunkSize && typeof message.content === "string") {
            write({ type: "model_start", id: p.id });
            for (let offset = 0; offset < message.content.length; offset += streamChunkSize) {
              const chunk = `data: ${JSON.stringify({ id: "offline", object: "chat.completion.chunk", model: body.model, choices: [{ index: 0, delta: { ...(offset === 0 ? { role: "assistant" } : {}), content: message.content.slice(offset, offset + streamChunkSize) }, finish_reason: null }] })}\n\n`;
              write({ type: "model_chunk", id: p.id, body: Buffer.from(chunk).toString("base64") });
              await Bun.sleep(100);
            }
            const final = `data: ${JSON.stringify({ id: "offline", object: "chat.completion.chunk", model: body.model, choices: [{ index: 0, delta: {}, finish_reason: finish }] })}\n\ndata: [DONE]\n\n`;
            write({ type: "model_end", id: p.id, body: Buffer.from(final).toString("base64") });
            modelOutcomes.push("offline_stream_ok");
            return;
          }
          const reply = body.stream
            ? `data: ${JSON.stringify({ id: "offline", object: "chat.completion.chunk", model: body.model, choices: [{ index: 0, delta: message, finish_reason: null }] })}\n\ndata: ${JSON.stringify({ id: "offline", object: "chat.completion.chunk", model: body.model, choices: [{ index: 0, delta: {}, finish_reason: finish }] })}\n\ndata: [DONE]\n\n`
            : JSON.stringify({ id: "offline", object: "chat.completion", model: body.model, choices: [{ index: 0, message, finish_reason: finish }], usage: { prompt_tokens: 1, completion_tokens: 1, total_tokens: 2 } });
          modelOutcomes.push("offline_ok");
          write({ type: "model", id: p.id, status: 200, contentType: body.stream ? "text/event-stream" : "application/json", body: Buffer.from(reply).toString("base64") });
          return;
        }
      } catch (error) {
        modelOutcomes.push(error instanceof Error && ["TimeoutError", "AbortError"].includes(error.name) ? "timeout_unknown" : "broker_unavailable");
        if (!stopped) write({ type: "model", id: p.id, status: 502, contentType: "application/json", body: Buffer.from('{"error":{"message":"live_broker_unavailable"}}').toString("base64") });
      }
    };
    void (async () => {
      let tail = "";
      const decoder = new TextDecoder();
      for await (const chunk of bridge!.stdout as ReadableStream<Uint8Array>) {
        tail += decoder.decode(chunk, { stream: true });
        let split: number;
        while ((split = tail.indexOf("\n")) >= 0) {
          const p = JSON.parse(tail.slice(0, split)); tail = tail.slice(split + 1);
          if (p.type === "ready") ready = true;
          else if (p.type === "frame") {
            const frame = JSON.parse(p.data);
            if (frame.type === "res") {
              if (methods.get(frame.id) === "sessions.abort") {
                const status = ["aborted", "no-active-run"].includes(frame.payload?.status) ? frame.payload.status : "unknown";
                flow.push({ step: "stop_ack", at: Date.now(), status, run: [...runs.values()].indexOf(frame.payload?.abortedRunId) + 1 });
                if (status === "aborted" && typeof frame.payload?.abortedRunId === "string") aborted.add(frame.payload.abortedRunId);
              }
              const key = sendKeys.get(frame.id);
              if (key && typeof frame.payload?.runId === "string") {
                runs.set(key, frame.payload.runId);
                if (!runStates.has(frame.payload.runId)) runStates.set(frame.payload.runId, "started");
              }
              sendKeys.delete(frame.id);
              if (!frame.ok && /^[A-Z_]+$/.test(frame.error?.code ?? "")) errors.push(`${methods.get(frame.id)}:${frame.error.code}:${/^[A-Z_]+$/.test(frame.error?.details?.code ?? "") ? frame.error.details.code : "no_detail_code"}:${/^[a-z_]+$/.test(frame.error?.details?.type ?? "") ? frame.error.details.type : "no_type"}`);
              methods.delete(frame.id);
            }
            if (frame.type === "event" && frame.event === "agent" && frame.payload?.stream === "lifecycle" && typeof frame.payload?.runId === "string") {
              const phase = frame.payload.data?.phase;
              if (phase === "start") executing.add(frame.payload.runId);
              if (["end", "error"].includes(phase)) executing.delete(frame.payload.runId);
              if (["start", "end", "error"].includes(phase)) flow.push({ step: "agent_lifecycle", at: Date.now(), state: phase, run: [...runs.values()].indexOf(frame.payload.runId) + 1 });
            }
            if (frame.type === "event" && frame.event === "chat" && typeof frame.payload?.runId === "string") {
              const state = frame.payload.state;
              if (["delta", "final", "error", "aborted"].includes(state)) runStates.set(frame.payload.runId, state);
              if (["final", "error", "aborted"].includes(state)) flow.push({ step: "chat_terminal", at: Date.now(), state, run: [...runs.values()].indexOf(frame.payload.runId) + 1 });
            }
            const hideResolution = dropApprovalResolved && frame.type === "event" && frame.event === "exec.approval.resolved";
            if (hideResolution) dropApprovalResolved = false;
            if (frame.type === "res" && lostAcks.delete(frame.id)) sockets.get(p.id)?.terminate();
            else if (!hideResolution) sockets.get(p.id)?.send(p.data);
          }
          else if (p.type === "closed") sockets.get(p.id)?.close();
          else if (p.type === "media") {
            media.get(p.id)?.(new Response(Buffer.from(p.body, "base64"), { status: p.status, headers: { "content-type": p.contentType ?? "application/octet-stream" } }));
            media.delete(p.id);
          }
          else if (p.type === "diagnostic") errors.push(p.code);
          else if (p.type === "model") void forward(p);
        }
      }
    })();
    await until(() => ready, 10000);
    await command(["podman", "exec", "-d", name, "sh", "-c", "exec openclaw gateway run > /home/node/gateway.log 2>&1"]);
    await until(async () => {
      const out = await command(["podman", "exec", name, "node", "-e", "const n=require('node:net').connect(18789,'127.0.0.1'); n.on('connect',()=>{console.log('ready');n.end()});n.on('error',()=>{})"]);
      return out.includes("ready");
    }, 90000);
    return { name, dataDir, url: `ws://127.0.0.1:${server.port}`, close, calls: () => calls, errors, modelOutcomes, runs, runStates, executing, aborted, flow,
      drop() { for (const ws of sockets.values()) ws.terminate(); },
      dropNextSendAck() { dropSendAck = true; },
      dropNextApprovalResolution() { dropApprovalResolved = true; },
      pause() { paused = true; for (const ws of sockets.values()) ws.terminate(); },
      resume() { paused = false; for (const id of sockets.keys()) if (!opened.has(id)) { opened.add(id); write({ type: "open", id }); } },
      exec: (args: string[]) => command(["podman", "exec", name, ...args]),
    };
  } catch (error) { await close(); throw error; }
}
