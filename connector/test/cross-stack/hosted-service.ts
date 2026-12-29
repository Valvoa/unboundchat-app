// SPDX-License-Identifier: MIT
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { userInfo } from "node:os";
import { createConnectorCore } from "../../src/core";
import { runCli } from "../../src/cli/main";
import type { ConnectorConfig } from "../../src/core/api";
import { E2EStore } from "../../src/e2e/store";
import { DeliveryStore } from "../../src/core/store";
import { HostedMailboxPump } from "../../src/e2e/hosted-mailbox-pump";
import { HostedE2ERuntime } from "../../src/e2e/hosted-runtime";
import { WssMailboxClient } from "../../src/e2e/mailbox";
import { MailboxTrustedAddAutoChannel } from "../../src/e2e/trusted-add-auto-channel";
import { monotonicClock, rebaseWait } from "../../src/shared/clock";
import { processContent } from "../../src/core/content";

const [root, port, controlPort] = process.argv.slice(2);
if (!root || !port || !controlPort) throw Error("harness_inputs_missing");
const configPath = join(root, "connector-config.json");
writeFileSync(configPath, JSON.stringify({ dataDir: join(root, "connector"), listen: { host: "127.0.0.1", port: Number(port) } }), { mode: 0o600 });
const code = readFileSync(join(root, "pair-code"), "utf8");
// Observe only operational enums/counts. The supervisor timestamps stdout with
// the same monotonic clock used for app and relay observations.
const logNext = DeliveryStore.prototype.log;
DeliveryStore.prototype.log = function (code, count = 1) {
  logNext.call(this, code, count);
  if (/^(add_auto[._]|hosted_|mailbox_fetch_|mailbox_wake_|trusted_add_)/.test(code))
    console.log(JSON.stringify({ code: 'r7_trace.connector', operation: code, count }));
};
const codes: string[] = [];
let reservationReceiptsRead = 0;
const fetches: { startedMs: number; completedMs?: number; after: number; through?: number; count?: number }[] = [];
const pendingFetch = new WeakMap<WssMailboxClient, typeof fetches[number]>();
const rpcSpans = new Map<string, { operation: string; ordinal: number; started: number }>();
let rpcOrdinal = 0;
type OrdinarySpan = { operation: 'fetch' | 'publish'; ordinal: number; started: number };
let ordinaryOrdinal = 0;
const publicationSpans = new Map<string, OrdinarySpan>();
const fetchSpans = new WeakMap<WssMailboxClient, OrdinarySpan>();
function ordinaryReturned(span: OrdinarySpan | undefined) {
  if (span) console.log(JSON.stringify({ code: 'r7_trace.ordinary', operation: span.operation,
    phase: 'returned', ordinal: span.ordinal, duration: Math.round(performance.now() - span.started) }));
}
const receiveAuto = MailboxTrustedAddAutoChannel.prototype.receive;
MailboxTrustedAddAutoChannel.prototype.receive = function (frame) {
  const handled = receiveAuto.call(this, frame);
  const span = frame.type === 'add_auto_rpc_result' ? rpcSpans.get(frame.request_id) : undefined;
  if (handled && span) {
    rpcSpans.delete(frame.request_id);
    const response = frame.response;
    const page = [response?.requests, response?.packets, response?.jobs].find(Array.isArray);
    const state = response?.channel === 'status' ? 'status'
      : response?.channel === 'survivor_evidence' ? 'survivor_evidence'
        : response?.more === true ? 'more' : 'complete';
    console.log(JSON.stringify({ code: 'r7_trace.rpc', operation: span.operation, phase: 'returned',
      ordinal: span.ordinal, duration: Math.round(performance.now() - span.started),
      ...(page ? { count: page.length, state } : {}) }));
  }
  return handled;
};
const traceOperations = new Set([
  'fetch', 'publish', 'add_auto_subscribe', 'add_auto_work_subscribe',
  'add_auto_terminal_probe', 'add_auto_terminal_fence', 'add_auto_group_terminal',
  'add_auto_group_register', 'add_auto_group_put', 'add_auto_group_inspect',
  'add_auto_group_close', 'add_auto_context_register', 'add_auto_origin_context',
  'add_auto_plan_register', 'add_auto_ticket_poll', 'add_auto_ticket_fence',
  'add_auto_ticket_result', 'add_auto_ticket_refusal', 'add_auto_read_poll',
  'add_auto_read_result', 'add_auto_notice', 'add_auto_legacy_recover',
  'add_auto_packet_probe', 'add_auto_packet_poll', 'add_auto_packet_terminal_store',
]);
const sendNext = WssMailboxClient.prototype.send;
WssMailboxClient.prototype.send = async function (frame) {
  const type = frame.type === 'add_auto_rpc' && typeof frame.frame === 'object' && frame.frame !== null && 'type' in frame.frame
    ? frame.frame.type : frame.type;
  if (typeof type === 'string' && traceOperations.has(type))
    console.log(JSON.stringify({ code: 'r7_trace.send', operation: type }));
  if (type === 'fetch' || type === 'publish') {
    const span: OrdinarySpan = { operation: type, ordinal: ++ordinaryOrdinal, started: performance.now() };
    if (type === 'fetch') fetchSpans.set(this, span);
    else if (typeof (frame.envelope as any)?.header?.id === 'string') {
      if (publicationSpans.size >= 128) publicationSpans.delete(publicationSpans.keys().next().value!);
      publicationSpans.set((frame.envelope as any).header.id, span);
    }
    console.log(JSON.stringify({ code: 'r7_trace.ordinary', operation: type, phase: 'started', ordinal: span.ordinal }));
  }
  if (frame.type === 'add_auto_rpc' && typeof frame.request_id === 'string' && typeof type === 'string') {
    // Correlation stays private in this bounded observer; stdout contains only
    // the closed frame enum, local ordinal and monotonic elapsed duration.
    if (rpcSpans.size >= 128) rpcSpans.delete(rpcSpans.keys().next().value!);
    const operation = traceOperations.has(type) ? type : 'unknown';
    const span = { operation, ordinal: ++rpcOrdinal, started: performance.now() };
    rpcSpans.set(frame.request_id, span);
    console.log(JSON.stringify({ code: 'r7_trace.rpc', operation, phase: 'started', ordinal: span.ordinal }));
  }
  if (frame.type === "fetch") {
    const observation = { startedMs: Date.now(), after: Number(frame.after) };
    fetches.push(observation); pendingFetch.set(this, observation);
    if (fetches.length > 2048) fetches.shift();
  }
  return sendNext.call(this, frame);
};
const bufferedAck = WssMailboxClient.prototype.sendBufferedAcknowledgement;
if (bufferedAck) WssMailboxClient.prototype.sendBufferedAcknowledgement = function (envelope, log, within) {
  return bufferedAck.call(this, envelope, (code, count) => {
    if (code === 'mailbox_ack_publish_ok') {
      ordinaryReturned(publicationSpans.get(envelope.header.id)); publicationSpans.delete(envelope.header.id);
    }
    log(code, count);
  }, within);
};
const noticeNext = MailboxTrustedAddAutoChannel.prototype.notices;
MailboxTrustedAddAutoChannel.prototype.notices = async function (auto, readResultsOnly) {
  const request = this.request;
  this.request = function (frame, expected, correlations, admit) {
    if (frame.type === 'add_auto_notice') {
      const saved = auto.store.entries<any>(auto.binding, 'auto_notices').find(row => row.value.envelope.header.id === frame.envelope.header.id)?.value;
      const phase = ['authorization', 'plan_start', 'plan_binding', 'evidence', 'status_changed'].includes(saved?.phase) ? saved.phase : 'other';
      console.log(JSON.stringify({ code: 'r7_trace.notice', phase }));
    }
    return request.call(this, frame, expected, correlations, admit);
  };
  try { return await noticeNext.call(this, auto, readResultsOnly); }
  finally { this.request = request; }
};
const readNext = WssMailboxClient.prototype.receive;
// Observe the real reader consuming the real reservation receipt. Forward its
// arguments, result and exceptions unchanged; this is not a mailbox adapter.
WssMailboxClient.prototype.receive = async function (...args) {
  const frame = await readNext.apply(this, args);
  if (frame?.type === 'stored') {
    ordinaryReturned(publicationSpans.get(frame.id)); publicationSpans.delete(frame.id);
  } else if (frame?.type === 'batch') {
    ordinaryReturned(fetchSpans.get(this)); fetchSpans.delete(this);
  }
  if (['batch', 'stored', 'pair', 'add_auto_rpc_result', 'add_auto_work_available'].includes(frame?.type))
    console.log(JSON.stringify({ code: 'r7_trace.receive', operation: frame.type,
      count: frame.type === 'batch' ? frame.envelopes.length : 1 }));
  if (frame?.type === "blob_reserved") reservationReceiptsRead++;
  if (frame?.type === "batch") {
    const observation = pendingFetch.get(this);
    if (observation) {
      observation.completedMs = Date.now(); observation.count = frame.envelopes.length;
      observation.through = Math.max(observation.after, ...frame.envelopes.map((e: any) => e.header.seq));
      pendingFetch.delete(this);
    }
  }
  return frame;
};
// Sensitivity only: retain negotiated wakes and real polling/clock/transport,
// but force the caller-selected old allowance at both scheduling and admission.
if (process.env.CROSS_STACK_WAKE_BUDGET_DEFAULT === "1") {
  const run = HostedMailboxPump.prototype.run;
  HostedMailboxPump.prototype.run = function (senders, poll, retryDelay) {
    return run.call(this, senders, sender => poll(sender, "default"), () => retryDelay("default"));
  };
}
const core = createConnectorCore();
// Observe the selected runtime; forward startup untouched and restore the method.
let hosted!: HostedE2ERuntime;
const startHosted = HostedE2ERuntime.start;
HostedE2ERuntime.start = async (...args) => hosted = await startHosted(...args);
let config!: ConnectorConfig;
let running!: Awaited<ReturnType<typeof core.startConnector>>;
let linger = "no";
// Model systemd's start at the actual installer boundary. Waiting for install
// to return deadlocks its enrollment/recovery observer against an unstarted core.
const installed = await runCli(["install", "--code", code, "--user", "--config", configPath], {
  home: join(root, "home"), stdout: line => { if (line.startsWith('{"code":')) codes.push(JSON.parse(line).code); },
  stderr: line => { if (line.startsWith('{"code":')) codes.push(JSON.parse(line).code); },
  execute: async argv => {
    if (argv[0] === "loginctl") {
      if (argv.length === 5 && argv[1] === "show-user" && argv[2] === userInfo().username && argv[3] === "-p" && argv[4] === "Linger") return { code: 0, stdout: `Linger=${linger}\n` };
      if (argv.length === 3 && argv[1] === "enable-linger" && argv[2] === userInfo().username) { linger = "yes"; return { code: 0, stdout: "" }; }
      throw Error("unexpected_install_command");
    }
    // The coordinator starts the foreground stock adapter after enrollment.
    if (argv.length === 5 && argv[0] === join(root, "bin/hermes") && argv[1] === "--profile" && argv[2] === "default" && argv[3] === "gateway" && argv[4] === "status") return { code: 0, stdout: "Gateway is not running\n" };
    if (argv[0] !== "systemctl") throw Error("unexpected_install_command");
    if (argv.includes("restart")) {
      const saved = JSON.parse(readFileSync(configPath, "utf8"));
      const witness = JSON.parse(readFileSync(join(root, "witness.json"), "utf8"));
      config = { ...saved, bootPairFile: join(root, "connector/boot-pair.json"), e2e: { ...saved.e2e, witness } };
      running = await core.startConnector(config);
    }
    return { code: 0, stdout: "" };
  },
  gatewayRecovery: {
    status: async () => running.status(),
    // This fixture's stock foreground adapter is started by the coordinator
    // after enrollment. There is no pre-existing gateway process to restart.
    running: async () => false,
    restart() { throw Error("unexpected_gateway_restart"); },
    log: code => codes.push(code),
  },
});
if (installed !== 0) { console.log(JSON.stringify({ codes })); throw Error("manual_cli_failed"); }

HostedE2ERuntime.start = startHosted;
if (!(hosted instanceof HostedE2ERuntime)) throw Error("hosted_runtime_not_selected");
const observer = new DeliveryStore(config.dataDir);
const db = observer.db;
const store = new E2EStore(db, readFileSync(join(config.dataDir, "e2e-wrapping.key")));
observer.encryptReceipts(store);
const binding = config.e2e!.hosted!.binding;
const server = Bun.serve({ hostname: "127.0.0.1", port: Number(controlPort), async fetch(request) {
  const url = new URL(request.url);
  switch (url.pathname) {
    case "/engine/stream-started":
      // Only the temporary sensitivity mutation reads this marker. Production
      // startup/transport never consults it; normal runs always consume receipts.
      Reflect.set(globalThis, "__unbound_xstack_skip_receipts", true);
      return Response.json({ observed: true });
    case "/engine/echo-inbound": {
      // Scripted engine republishes an already admitted, durable user event.
      // Its file identity/manifest comes from production storage, never a fixture.
      const event = observer.message(binding, url.searchParams.get("message")!, url.searchParams.get("conversation")!);
      if (event.direction !== "app_to_hermes" || event.metadata.contentKind !== "media") throw Error("inbound_media_event_missing");
      hosted.publish(processContent({ op: "send", content: event.content }, event));
      return Response.json({ published: true });
    }
    case "/health": return Response.json({ instance: process.env.CROSS_STACK_INSTANCE });
    case "/list": return Response.json(store.list(config.e2e!.hosted!.binding));
    case "/state": return Response.json({ actions: store.entries<any>(config.e2e!.hosted!.binding, "ledger_action").map(row => ({ id: row.value.identity.id, state: row.value.state })), inbox: store.entries<any>(config.e2e!.hosted!.binding, "inbox").map(row => ({ requestId: row.value.payload.request_id, operation: row.value.payload.operation, state: row.value.state })) });
    case "/status": return Response.json(running.status());
    case "/wake-observation": {
      const budget = store.get<any>(binding, "budget");
      return Response.json({ fetches, fetchesUsed: budget?.fetch ?? 0, profile: budget?.profile ?? "default",
        windowRemainingMs: budget ? rebaseWait(budget.windowWait, monotonicClock, 60000, 60000).remaining : 0,
        budgetDelayMs: Reflect.get(hosted, "transport")?.workRetryDelay(budget?.profile ?? "default") ?? 0 });
    }
    case "/diagnostics": return Response.json({ reservationReceiptsRead, codes: [...codes, ...observer.logs(10000).map(line => JSON.parse(line).code)] });
    default: return new Response(null, { status: 404 });
  }
} });
process.on("SIGTERM", () => { void (async () => { await server.stop(true); observer.close(); await running.stop(); process.exit(0); })(); });
