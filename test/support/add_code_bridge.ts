// SPDX-License-Identifier: MIT
// IPC replaces only sockets and HTTP. All protocol, quota, receipt and durable
// membership decisions run through production connector and relay classes.
import { Database } from "bun:sqlite";
import { createInterface } from "node:readline";
import { E2EStore } from "../../connector/src/e2e/store";
import { createIdentity, loadIdentity, PairingSessions, saveIdentity } from "../../connector/src/e2e/pairing";
import { MembershipManager } from "../../connector/src/e2e/membership";
import { E2EAppTransport, type SecureAppPort } from "../../connector/src/e2e/transport";
import type { MailboxClient } from "../../connector/src/e2e/mailbox";
import { C, hex, publicKey, random } from "../../connector/src/e2e/crypto";
import { openBootstrap, signList } from "../../connector/src/e2e/wire";
import * as wire from "../../connector/src/e2e/trusted-add-code-wire";
import { MemoryMailboxStorage } from "../../relay/src/mailbox/storage";
import { AddCodeRendezvous } from "../../relay/src/mailbox/add-code";
import { AddCodeReadMailbox } from "../../relay/src/mailbox/add-code-read";

const diagnostics: string[] = [];
console.log = (line: string) => diagnostics.push(line);
const db = new Database(":memory:"), store = new E2EStore(db, random(32));
const binding = "gw-dart-add-code";
let origin = "https://mail.test", connectorUrl = "wss://mail.test/e2e/v1";
const self = createIdentity(), a = createIdentity(true), owner = random(32);
let time = Date.now(), mono = 100;
const clock = { id: "dart-bridge", now: () => mono };
const list = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32),
  owner_key: hex(publicKey("Ed25519", owner)), connector: self.device,
  devices: [a.device] }, "owner", owner);
store.install(list, list.body.owner_key); saveIdentity(store, binding, self);
let sessions = new PairingSessions(store, binding, self, () => time,
  code => diagnostics.push(code), clock);
let membership = new MembershipManager(store, binding, self, sessions);
const rendezvous = new AddCodeRendezvous(new MemoryMailboxStorage(), () => time);
const reads = new AddCodeReadMailbox(new MemoryMailboxStorage(), () => time);
const principal = (connector: boolean) => ({ binding, endpoint: connector ? self.device.id : a.device.id,
  connector, admin: !connector, ip: connector ? "connector" : "owner" });
const memberSession = () => ({ binding, endpoint: self.device.id,
  listHash: wire.codeHash(store.list(binding)) }) as any;
const snapshotSaved = new Map<string, string>();
const queuedTickets = new Set<string>();
async function releaseTicket(ticket: string) {
  const poll = await rendezvous.member({ type: "add_code_ticket_poll", ticket_id: ticket }, principal(true), origin) as any;
  for (const row of poll.packets) {
    const response = sessions.code.redeem(row.packet);
    await rendezvous.member({ type: "add_code_ticket_result", packet_hash: row.packet_hash,
      packet: response }, principal(true), origin);
  }
  await sync();
}
async function sync() {
  const routes = sessions.code.routes();
  for (const ticket of snapshotSaved.keys()) {
    if (/^[0-9a-f]{32}$/.test(ticket) && snapshotSaved.get(ticket) === "registered" &&
        !routes.some(r => r.ticket_id === ticket)) {
      const completed = store.entries<any>(binding, "code_cleanup").some(row =>
        row.value.ticket_id === ticket && row.value.completed === true);
      await rendezvous.member({ type: "add_code_ticket_close", ticket_id: ticket,
        ...(completed ? { completed: true } : {}) }, principal(true), origin);
      snapshotSaved.set(ticket, "closed");
    }
  }
  for (const r of routes) {
    if (snapshotSaved.has(r.ticket_id)) continue;
    await rendezvous.member({ type: "add_code_ticket_register", ticket_id: r.ticket_id,
      header: r.header }, principal(true), origin);
    snapshotSaved.set(r.ticket_id, "registered");
  }
  const snapshot = sessions.code.relaySnapshot();
  for (const [kind, rows] of [["status", snapshot.statuses], ["plan", snapshot.plans]] as const) {
    for (const route of rows) {
      const key = `${kind}:${route.pair_id}:${route.plan_id ?? ""}`, encoded = JSON.stringify(route);
      if (snapshotSaved.get(key) === encoded) continue;
      await reads.member({ type: `add_code_${kind}_register`, route }, memberSession(),
        store.list(binding) as any, () => {}, "connector");
      snapshotSaved.set(key, encoded);
    }
  }
}
function publicPlan(plan: any) {
  return { plan_id: plan.plan_id, clientActionId: plan.clientActionId,
    next_epoch: plan.next_epoch, previous: plan.previous, remove: plan.remove,
    added: plan.added, proposals: plan.proposals, candidate_hash: plan.candidate_hash,
    ...(plan.pair_id ? { plan_binding: store.get<any>(binding, "code_pair", plan.pair_id).plan_binding } : {}) };
}
function chatTransport() {
  // Only the stock-agent reply is synthetic. App scope admission, action
  // validation, dispatch, encryption and replay handling remain production.
  const transport = new E2EAppTransport(store, binding, self, {} as MailboxClient,
    code => diagnostics.push(code), { clock });
  let accepted = 0;
  transport.attach({
    register: (_binding, deviceId) => ({ protocolVersion: 3, deviceId,
      deviceGeneration: crypto.randomUUID(), createdAt: time }),
    profile: (_binding, deviceId, deviceGeneration, request) => ({ protocolVersion: 3,
      deviceId, deviceGeneration, capabilityRevision: 1, capabilities: request!.capabilities }),
    authorize: () => {},
    submitSecure: async (_binding, _scope, action, acceptance) => {
      if (action.type !== "send_text" || action.text !== "fixture request") throw Error("invalid_shape");
      acceptance.beforeAccept(); accepted++;
      transport.publish({ event: { eventId: crypto.randomUUID(), gatewayId: binding,
        channelId: action.channelId, conversationId: action.conversationId,
        content: "fixture reply", metadata: { version: 2, contentKind: "text", textFormat: "plain" } } as any,
        notify_class: "final", preview: null, displayText: "fixture reply", cron: null });
      return { status: 202, value: { type: "message_accepted", clientMessageId: action.clientMessageId } };
    },
  } as SecureAppPort);
  return { transport, accepted: () => accepted };
}
async function handle(operation: string, body: any): Promise<any> {
  if (operation === "init") {
    origin = body.origin ?? origin; connectorUrl = body.connectorUrl ?? connectorUrl;
    // A long membership history. Every owner-signed epoch must rotate each
    // survivor's encryption key, exactly as real device changes do.
    const chain = [list];
    for (let epoch = 2; epoch <= (body.epochs ?? 1); epoch++) {
      const old = store.list(binding);
      for (const peer of [self, a]) {
        const fresh = createIdentity(); peer.encryption = fresh.encryption;
        peer.device = { ...peer.device, enc_key: fresh.device.enc_key, key_id: fresh.device.key_id };
      }
      store.install(signList({ ...old.body, epoch, previous: wire.codeHash(old),
        connector: self.device, devices: [a.device] }, "owner", owner), old.body.owner_key);
      chain.push(store.list(binding));
    }
    saveIdentity(store, binding, self);
    return { binding, list: store.list(binding), chain, now: time,
    authority: { signing: Buffer.from(a.signing).toString("base64"),
      encryption: Buffer.from(a.encryption).toString("base64"), endpoint: a.device.id,
      keyId: a.device.key_id, admin: true, ownerSeed: Buffer.from(owner).toString("base64") } };
  }
  if (operation === "advance") { time += body.ms; mono += body.ms; sessions.code.sweep(); return { now: time }; }
  if (operation === "restart") {
    sessions = new PairingSessions(store, binding, self, () => time, code => diagnostics.push(code), clock);
    membership = new MembershipManager(store, binding, self, sessions); return {};
  }
  if (operation === "offer") {
    const offered = sessions.code.offer(a.device.id, body, connectorUrl);
    await sync(); return { type: "pair", pair_id: offered.pair_id, envelope: offered.envelope };
  }
  if (operation === "frame") return rendezvous.member(body, principal(false), origin);
  if (operation === "pair") {
    let pairOperation: string | undefined;
    if (body.dropOperations !== undefined && body.envelope.header.recipients[0]?.key_id === self.device.key_id) {
      const saved = store.get<any>(binding, "code_pair", body.pair_id);
      pairOperation = openBootstrap(body.envelope, binding, self, saved.reserved).operation;
      if (body.dropOperations.includes(pairOperation)) return { frames: [], operation: pairOperation };
    }
    const response = sessions.receive(body.pair_id, body.envelope); await sync();
    return { frames: response ? [{ type: "pair", pair_id: body.pair_id, envelope: response }] : [], operation: pairOperation };
  }
  if (operation === "request") {
    let result: any;
    if (body.operation === "trusted_add_status") result = sessions.code.status(a.device.id, body.body);
    else if (body.operation === "trusted_add_approve") result = sessions.code.approve(a.device.id, body.body);
    else if (body.operation === "trusted_add_cancel") result = sessions.code.cancel(a.device.id, body.body);
    else if (body.operation === "membership_prepare") {
      const plan = membership.prepare(a.device.id, body.body); membership.stageConnector(plan.plan_id);
      result = publicPlan(membership.plan(plan.plan_id));
    } else if (body.operation === "key_proposal") {
      membership.propose(a.device.id, body.body.plan_id, body.body.proposal);
      result = publicPlan(membership.plan(body.body.plan_id));
    } else throw Error("unsupported_operation");
    await sync(); return result;
  }
  if (operation === "commit") {
    const result = membership.commit(body.plan_id, body.list, a.device.id);
    // The store, not the old bootstrap descriptor, owns the rotated identity.
    const fresh = loadIdentity(store, binding);
    self.encryption.fill(0); self.encryption = fresh.encryption; self.device = fresh.device;
    await sync(); return { list: result };
  }
  if (operation === "release_ticket_results") {
    for (const ticket of queuedTickets) await releaseTicket(ticket);
    return {};
  }
  if (operation === "http") {
    const input = body.body;
    if (body.path.endsWith("/fetch")) return { status: 200, body: await rendezvous.fetch(input, "joiner") };
    if (body.path.endsWith("/ticket")) {
      const pending = await rendezvous.ticket(input, origin, "joiner") as any;
      // Explicit queue tests stop before connector reservation/result creation.
      // Every retrieval still exercises the real relay's exact-packet quotas.
      if (body.deferTicketResult) queuedTickets.add(input.header.ticket_id);
      if (queuedTickets.has(input.header.ticket_id)) return { status: 200, body: pending };
      if (pending.pending) await releaseTicket(input.header.ticket_id);
      return { status: 200, body: await rendezvous.ticket(input, origin, "joiner") };
    }
    await sync();
    const response = await reads.request(input, binding, "joiner") as any;
    if (response.type === "add_code_read_pending") {
      const poll = await reads.member({ type: "add_code_read_poll", limit: 8 }, memberSession(),
        store.list(binding) as any, () => {}, "connector") as any;
      for (const job of poll.requests) {
        const result = sessions.code.readResult(job.kind, job.endpoint, job.request);
        await reads.member({ type: "add_code_read_result", request_id: result.request_id,
          response: result }, memberSession(), store.list(binding) as any, () => {}, "connector");
      }
    }
    return { status: 200, body: await reads.request(input, binding, "joiner") };
  }
  if (operation === "inspect") return { list: store.list(binding), diagnostics };
  if (operation === "snapshot") {
    const { transport } = chatTransport();
    const scope = transport.enrollScope(a.device.id);
    store.enqueue(binding, self, { kind: "app_v3", operation: "device_scope",
      request_id: hex(random(16)), scope: null, body: { endpoint: a.device.id, scope }, preview: null }, "silent");
    return { envelopes: store.pendingOutgoing(binding, self.device.id) };
  }
  if (operation === "admit_endpoint") {
    store.assertNotRetired(binding, body.endpoint); return {};
  }
  if (operation === "chat_scope") {
    const { transport } = chatTransport();
    return { scope: transport.enrollScope(body.endpoint), action: { type: "send_text",
      channelId: crypto.randomUUID(), conversationId: crypto.randomUUID(),
      clientMessageId: crypto.randomUUID(), text: "fixture request" } };
  }
  if (operation === "chat") {
    const app = chatTransport();
    await app.transport.receive(body.envelope);
    if (app.accepted() !== 1) throw Error("chat_dispatch_failed");
    return { envelopes: store.pendingOutgoing(binding, self.device.id) };
  }
  throw Error("unsupported_operation");
}
for await (const line of createInterface({ input: process.stdin, crlfDelay: Infinity })) {
  const request = JSON.parse(line);
  try {
    const result = await handle(request.operation, request.body);
    const notices = ["code_progress_notifications", "code_notifications", "code_plan_notifications"].flatMap(kind =>
      store.entries<any>(binding, kind).map(row => ({ pair_id: row.value.pair_id, envelope: row.value.envelope })));
    process.stdout.write(JSON.stringify({ id: request.id, result, notices }) + "\n");
  } catch (error) {
    // No exception payload crosses the boundary: failures can contain packets.
    process.stdout.write(JSON.stringify({ id: request.id, error: error instanceof Error &&
      /^[a-z][a-z0-9_]{0,63}$/.test(error.message) ? error.message : "bridge_failed" }) + "\n");
  }
}
db.close();
