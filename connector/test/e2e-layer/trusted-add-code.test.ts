// SPDX-License-Identifier: MIT
import { expect, setDefaultTimeout, spyOn, test } from "bun:test";
import { Database } from "bun:sqlite";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { C, cat, hex, hpkeOpen, hpkeSeal, publicKey, random, sign, unhex } from "../../src/e2e/crypto";
import * as connectorCrypto from "../../src/e2e/crypto";
import { bootstrapEnvelope, domain, openBootstrap, padded, signList, unpad, type Identity } from "../../src/e2e/wire";
import { E2EStore } from "../../src/e2e/store";
import { createIdentity, loadIdentity, PairingSessions, saveIdentity } from "../../src/e2e/pairing";
import { MembershipManager } from "../../src/e2e/membership";
import { TrustedAddCodeSessions } from "../../src/e2e/trusted-add-code";
import { HostedE2ERuntime } from "../../src/e2e/hosted-runtime";
import { MailboxTrustedAddCodeChannel } from "../../src/e2e/trusted-add-code-channel";
import * as wire from "../../src/e2e/trusted-add-code-wire";
import { fixture } from "../hardening/fixtures";
import { E2EAppTransport, TRUSTED_ADD_CODE_CAPABILITY, TRUSTED_ADD_CODE_PROGRESS_CAPABILITY, TRUSTED_ADD_CODE_OWNER_PASS_CAPABILITY } from "../../src/e2e/transport";
// Real SQLite/crypto and process-death integration: negotiation reached 5.9 s
// with 14 busy loops before fixture fixes (6.3 s in CI). Allow >2x margin for
// the remaining durable commits and subprocesses in this file only.
setDefaultTimeout(15_000);

const version = { extension: "trusted_add_code_v1", revision: 6 };
const id = () => hex(random(16));

function setup(extraAdmin = false) {
  const parent = join(import.meta.dir, ".scratch"); mkdirSync(parent, { recursive: true });
  const dir = mkdtempSync(join(parent, "add-code-")), path = join(dir, "state.sqlite"), key = random(32);
  let db = new Database(path), store = new E2EStore(db, key);
  let self = createIdentity(), sessions: PairingSessions, code: TrustedAddCodeSessions, membership: MembershipManager;
  const a = createIdentity(true), b = createIdentity(), otherAdmin = createIdentity(true), owner = random(32), binding = "gw-add-code", logs: string[] = [];
  const time = { wall: Date.now(), mono: 100, boot: "test-boot" };
  const clock = { get id() { return time.boot; }, now: () => time.mono };
  const list = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: hex(publicKey("Ed25519", owner)), connector: self.device, devices: extraAdmin ? [a.device, otherAdmin.device].sort((a,b) => a.id.localeCompare(b.id)) : [a.device] }, "owner", owner);
  store.install(list, list.body.owner_key); saveIdentity(store, binding, self);
  function attach() {
    sessions = new PairingSessions(store, binding, self, () => time.wall, c => logs.push(c), clock);
    code = sessions.code;
    membership = new MembershipManager(store, binding, self, sessions);
  }
  attach();
  const request = { ...version, origin: "https://mail.test", locator: "AB", record_id: id(), record_salt: id(), binding, requester: a.device.id, clientActionId: id(), epoch: 1, list_hash: wire.codeHash(list), owner_key: list.body.owner_key, admin: false };
  const ownerRequest = (r = request, seed = owner) => ({ request: r, owner_signature: wire.signCodeMessage("offer-request", r, seed).signature });
  const offered = code!.offer(a.device.id, ownerRequest(), "wss://mail.test/e2e/v1");
  const offerResult = openBootstrap(offered.envelope, binding, a, self.device).body;
  const offer = offerResult.offer as wire.CodeOffer, ticket = offerResult.ticket as wire.CodeTicket, pairId = offered.pair_id;
  const hash = offer.body.ticket_hash;
  const status = () => code!.status(a.device.id, { clientActionId: id(), pair_id: pairId, offer_hash: wire.codeHash(offer) });
  function ticketPacket(peer = b, changes: any = {}, proofKey = ticket.ticket_key) {
    const body = { ...version, origin: ticket.origin, ticket_id: ticket.ticket_id, ticket_hash: hash, request_id: id(), device: peer.device, issued: ticket.issued, expires: ticket.expires, ...changes };
    const proof = wire.ticketRequestProof(proofKey, body), signature = wire.signCodeMessage("ticket-redeem-signature", body, peer.signing, proof).signature;
    const header = { ...version, origin: ticket.origin, ticket_id: ticket.ticket_id, request_id: body.request_id };
    const ctx = wire.ticketHpkeContext("request", hash, header), seal = hpkeSeal(unhex(ticket.bootstrap_enc), ctx.info, ctx.aad, padded({ body, proof, signature }, 4096));
    return { header, enc: hex(seal.enc), ciphertext: hex(seal.ct) };
  }
  const packet = ticketPacket();
  function redeem() {
    const result = code!.redeem(packet), ctx = wire.ticketHpkeContext("result", hash, result.header);
    const opened = unpad(hpkeOpen(b.encryption, unhex(result.enc), ctx.info, ctx.aad, unhex(result.ciphertext)));
    expect(opened.body.offer).toEqual(offer);
    expect(opened.mac).toBe(wire.ticketResultMac(ticket.ticket_key, opened.body));
    return result;
  }
  const envelope = (operation: string, body: unknown, peer = b) => bootstrapEnvelope(binding, { kind: version.extension, revision: 6, operation, body }, peer, self.device);
  const receive = (operation: string, body: unknown) => sessions!.receive(pairId, envelope(operation, body));
  let transcript: any, proof: any, ready: any, comparison: any, approval: any;
  function challenge() {
    receive("chain_request", { device: b.device, invitation_hash: wire.codeHash(offer.body.invitation), after_epoch: 0 });
    const hello = { pair_id: pairId, offer_hash: wire.codeHash(offer), invitation_hash: wire.codeHash(offer.body.invitation), sas_commitment: offer.body.sas_commitment, device: b.device, device_nonce: hex(random(32)) };
    const packet = envelope("hello", hello), result = sessions!.receive(pairId, packet)!;
    const opened = openBootstrap(result, binding, b, self.device).body;
    transcript = opened.transcript;
    wire.verifyCodeTranscript(offer, transcript, b.device, hello.device_nonce, time.wall);
    proof = { ...opened, device_proof: wire.codePairValues(transcript, offer.body.invitation.body.qr.secret).device_proof, device_signature: wire.signCodeMessage("pair-transcript", transcript, b.signing).signature };
    return { packet, result, hello };
  }
  function prove() { receive("proof", proof); }
  function readiness() {
    ready = wire.signCodeMessage("ready", { ...version, pair_id: pairId, offer_hash: wire.codeHash(offer), transcript_hash: wire.codeHash(transcript), device_id: b.device.id, displayed: true }, b.signing);
    receive("ready", ready);
  }
  function compare() {
    comparison = wire.signCodeMessage("joiner-comparison", { ...wire.comparisonContext(offer, transcript), sas_commitment: offer.body.sas_commitment, confirmation_action_id: id() }, b.signing);
    receive("comparison", comparison);
  }
  function approvalBody(changes = {}) {
    return { ...wire.comparisonContext(offer, transcript), b_confirmation_hash: wire.codeHash(comparison), approval_action_id: id(), issued: time.wall, ...changes };
  }
  function approve() {
    approval = wire.signCodeMessage("approve", approvalBody(), owner);
    return code!.approve(a.device.id, { clientActionId: approval.body.approval_action_id, approval });
  }
  function toApproved() { redeem(); challenge(); prove(); readiness(); compare(); approve(); }
  const prepareRequest = { clientActionId: id(), expectedEpoch: 1, remove: [], pair_id: pairId };
  function stage() {
    const p = membership!.prepare(a.device.id, prepareRequest); membership!.stageConnector(p.plan_id); return membership!.plan(p.plan_id);
  }
  function proposal(planId: string, peer = a) {
    const seed = random(32), body = { plan_id: planId, binding, next_epoch: 2, previous: wire.codeHash(list), endpoint_id: peer.device.id, key_id: id(), enc_key: hex(publicKey("X25519", seed)) };
    const proposal = { body, signature: hex(sign(peer.signing, cat(domain("key-proposal"), C(body)))) };
    return { seed, proposal };
  }
  function successor(planId: string) {
    const p = membership!.plan(planId);
    const rotated = [list.body.connector, ...list.body.devices].map(d => {
      const q = p.proposals.find(q => q.body.endpoint_id === d.id).body;
      return { ...d, key_id: q.key_id, enc_key: q.enc_key };
    });
    return signList({ ...list.body, epoch: 2, previous: p.previous, connector: rotated[0]!, devices: [...rotated.slice(1), b.device].sort((a,b) => a.id.localeCompare(b.id)) }, "owner", owner);
  }
  function cancel(reason = "sas_mismatch") { return code!.cancel(a.device.id, { pair_id: pairId, clientActionId: request.clientActionId, reason }); }
  function joinStatus() {
    const body = { ...version, binding, pair_id: pairId, offer_hash: wire.codeHash(offer), transcript_hash: transcript ? wire.codeHash(transcript) : null, device_id: b.device.id, request_id: id() };
    const envelope = code!.joinStatus(wire.signCodeMessage("join-status", body, b.signing));
    return openBootstrap(envelope, binding, b, self.device).body;
  }
  function evidence(planId: string, recipient = "predecessor", peer = a) {
    const s = status(), body = { ...version, binding, pair_id: pairId, offer_hash: wire.codeHash(offer), plan_id: planId, plan_binding_hash: wire.codeHash(s.plan_binding), predecessor_epoch: 1, predecessor_hash: wire.codeHash(list), device_id: peer.device.id, request_id: id(), recipient };
    const request = wire.signCodeMessage("survivor-evidence-request", body, peer.signing);
    return { request, result: code!.evidence(request) };
  }
  function restart() {
    store.destroy(); db.close(); db = new Database(path); store = new E2EStore(db, key); self = loadIdentity(store, binding); attach();
  }
  return { dir, path, key, binding, a, b, otherAdmin, owner, list, time, logs, request, ownerRequest, offer, ticket, pairId, offered, packet, ticketPacket, redeem, envelope, receive, challenge, prove, readiness, compare, approve, approvalBody, toApproved, stage, proposal, successor, status, cancel, joinStatus, evidence, restart,
    get store() { return store; }, get self() { return self; }, get code() { return code!; }, get sessions() { return sessions!; }, get membership() { return membership!; }, get proof() { return proof; }, get transcript() { return transcript; }, get comparison() { return comparison; }, get approval() { return approval; },
    close() { store.destroy(); db.close(); key.fill(0); rmSync(dir, { recursive: true, force: true }); },
  };
}

function bootstrapInbox(f: ReturnType<typeof setup>) {
  const runtime = Object.assign(Object.create(HostedE2ERuntime.prototype), {
    store: f.store, binding: f.binding, pairing: f.sessions,
    core: { log: (code: string) => f.logs.push(code) },
  });
  return runtime as { drainPairs(): Promise<void> };
}

test("r6 cumulative owner evidence includes proof before display readiness", () => {
  const f = setup();
  try {
    f.store.put(f.binding, "trusted_add_code_owner_pass_capable", f.a.device.id, true);
    const notice = () => f.store.entries<any>(f.binding, "code_progress_notifications")
      .find(row => row.value.envelope.header.recipients[0].id === f.a.device.id)!.value.envelope;
    f.redeem();
    expect(openBootstrap(notice(), f.binding, f.a, f.self.device).body.proof).toBeNull();
    f.challenge(); f.prove();
    const proved = openBootstrap(notice(), f.binding, f.a, f.self.device).body;
    expect(proved.state).toBe("joining");
    expect(proved.proof).toEqual(f.proof);
    expect(proved.readiness).toBeNull();
    f.readiness();
    const ready = notice();
    const status = openBootstrap(ready, f.binding, f.a, f.self.device).body;
    expect(status.state).toBe("comparing");
    expect(status.readiness).toEqual(f.status().readiness);
    wire.verifyCodeMessage("ready", status.readiness, f.b.device.sign_key);
    // Identical signed readiness does not mint new ciphertext or reset retry.
    f.receive("ready", status.readiness);
    expect(notice()).toEqual(ready);
  } finally { f.close(); }
});

test.each([false, true])("r6 owner pass is negotiated, preserves every survivor and reuses prepare after lost approval: %s", async negotiated => {
  const f = setup(true), delivered: any[] = [];
  const synchronized: string[] = [];
  const channel = {
    revision: 6 as const, synchronize: async () => { synchronized.push("reads"); }, register: async () => {},
    ...(negotiated ? { synchronizeMetadata: async () => { synchronized.push("metadata"); } } : {}),
    retire: async () => {}, offer: async (_pair: string, envelope: any) => { delivered.push(envelope); }, listen: () => () => {},
    pair: async (_pair: string, envelope: any) => { delivered.push(envelope); },
  };
  const transport = new E2EAppTransport(f.store, f.binding, f.self,
    { send: async () => {}, receive: async () => { throw Error("unexpected_receive"); }, close: async () => {} },
    code => f.logs.push(code), { pairing: f.sessions, membership: f.membership,
      trustedAddCode: channel, pairOffers: { url: "wss://mail.test/e2e/v1", deliver: () => {} } });
  const scope = { deviceId: crypto.randomUUID(), deviceGeneration: 1, capabilityRevision: 1 };
  f.store.put(f.binding, "scope", f.a.device.id, { endpoint: f.a.device.id, scope, accept: "" });
  transport.attach({ authorize: () => {} } as any);
  const request = (operation: string, body: any) => (transport as any).dispatch(f.a.device.id,
    { kind: "app_v3", operation, request_id: id(), scope, body, preview: null });
  try {
    await transport.initializeTrustedAddCode();
    await request("protocol", { maxVersion: 3, accept: [TRUSTED_ADD_CODE_CAPABILITY,
      TRUSTED_ADD_CODE_PROGRESS_CAPABILITY, ...(negotiated ? [TRUSTED_ADD_CODE_OWNER_PASS_CAPABILITY] : [])] });
    f.redeem(); f.challenge(); f.prove(); f.readiness(); f.compare();
    const progress = f.store.entries<any>(f.binding, "code_progress_notifications")
      .filter(row => row.value.state === "joiner_confirmed")
      .map(row => row.value.envelope).find(e => e.header.recipients[0].id === f.a.device.id);
    const evidence = openBootstrap(progress, f.binding, f.a, f.self.device);
    expect(evidence.operation).toBe(negotiated ? "owner_status" : "status_changed");
    if (negotiated) {
      expect(evidence.body.comparison).toEqual(f.comparison);
      wire.verifyComparison(evidence.body.comparison, f.offer, f.transcript, f.time.wall);
    } else expect(Object.keys(evidence.body).sort()).toEqual(["offer_hash", "pair_id"]);
    const joinerProgress = f.store.entries<any>(f.binding, "code_progress_notifications")
      .find(row => row.value.state === "joiner_confirmed" &&
        row.value.envelope.header.recipients[0].id === f.b.device.id)!;
    const joinerStatus = openBootstrap(joinerProgress.value.envelope, f.binding, f.b, f.self.device);
    expect(joinerStatus.operation).toBe(negotiated ? "join_status" : "status_changed");
    if (negotiated) {
      expect(joinerStatus.body.state).toBe("joiner_confirmed");
      expect(joinerStatus.body.approval).toBeNull();
      expect(joinerStatus.body.receipt).toBeNull();
      expect(f.store.entries<any>(f.binding, "code_progress_notifications")
        .filter(row => row.value.envelope.header.recipients[0].id === f.b.device.id)).toHaveLength(1);
    }
    const approval = wire.signCodeMessage("approve", f.approvalBody(), f.owner);
    const body = { clientActionId: approval.body.approval_action_id, approval };
    if (negotiated) {
      const stage = f.membership.stageConnector;
      f.membership.stageConnector = () => { throw Error("injected_staging_failure"); };
      try {
        f.store.put(f.binding, "inbox", "staging-fault", {
          state: "accepted", epoch: 1, seq: 1, sender: f.a.device.id,
          payload: { kind: "app_v3", operation: "trusted_add_approve", request_id: id(), scope, body, preview: null },
        });
        await transport.drain();
        expect(f.logs).toContain("injected_staging_failure");
        expect(f.status().state).toBe("joiner_confirmed");
        expect(f.status().approval).toBeNull();
        expect(f.store.entries(f.binding, "membership_plan")).toHaveLength(0);
        expect(f.store.entries(f.binding, "staged_key")).toHaveLength(0);
      } finally { f.membership.stageConnector = stage; }
    }
    const accepted = (await request("trusted_add_approve", body)).body;
    expect(accepted.state).toBe(negotiated ? "staging" : "approved");
    if (negotiated) {
      const prepared = f.store.entries<any>(f.binding, "code_plan_notifications")
        .find(row => row.value.envelope.header.recipients[0].id === f.a.device.id)!;
      const evidence = openBootstrap(prepared.value.envelope, f.binding, f.a, f.self.device);
      expect(evidence.operation).toBe("owner_plan");
      expect(evidence.body.status.approval).toEqual(approval);
      expect(evidence.body.status.plan_binding).toEqual(accepted.plan_binding);
      expect(evidence.body.plan.plan_binding).toEqual(accepted.plan_binding);
      expect(evidence.body.plan.plan_id).toBe(accepted.plan_id);
      expect(evidence.body.plan.proposals).toEqual([]);
    }
    expect(f.store.entries(f.binding, "membership_plan")).toHaveLength(negotiated ? 1 : 0);
    // Retrying a lost reply cannot allocate a second plan or rotate twice.
    expect((await request("trusted_add_approve", body)).body.plan_id).toBe(accepted.plan_id);
    const prepare = { clientActionId: body.clientActionId, expectedEpoch: 1, remove: [], pair_id: f.pairId };
    const plan = (await request("membership_prepare", prepare)).body;
    expect(f.store.entries(f.binding, "membership_plan")).toHaveLength(1);
    expect(plan.proposals.map((q: any) => q.body.endpoint_id)).toEqual([f.self.device.id]);
    const invented = (d: any) => ({ ...d, key_id: id(), enc_key: hex(publicKey("X25519", random(32))) });
    const forged = signList({ ...f.list.body, epoch: 2, previous: plan.previous,
      connector: invented(f.list.body.connector),
      devices: [...f.list.body.devices.map(invented), f.b.device].sort((a, b) => a.id.localeCompare(b.id)),
    }, "owner", f.owner);
    expect(() => f.membership.commit(plan.plan_id, forged, f.a.device.id)).toThrow("revision_conflict");
    for (const peer of [f.otherAdmin, f.a]) {
      f.membership.propose(peer.device.id, plan.plan_id, f.proposal(plan.plan_id, peer).proposal);
    }
    f.code.proposalsReady(f.membership.plan(plan.plan_id));
    f.code.proposalsReady(f.membership.plan(plan.plan_id));
    if (negotiated) {
      const notices = f.store.entries<any>(f.binding, "code_plan_notifications")
        .filter(row => row.value.envelope.header.recipients[0].id === f.a.device.id);
      expect(notices).toHaveLength(1);
      const ready = openBootstrap(notices[0]!.value.envelope, f.binding, f.a, f.self.device);
      expect(ready.operation).toBe("owner_plan");
      expect(ready.body.status.missing_survivors).toEqual([]);
      expect(ready.body.status.comparison).toEqual(f.comparison);
      expect(ready.body.plan.proposals).toEqual(f.membership.plan(plan.plan_id).proposals);
    }
    const next = f.successor(plan.plan_id);
    // Commit through the real handler: pre-registration terminal delivery is
    // attempted before identity activation; atomic commit remains unchanged.
    synchronized.length = 0;
    await request("membership_commit", { plan_id: plan.plan_id, list: next });
    expect(synchronized).toEqual([negotiated ? "metadata" : "reads"]);
    const first = openBootstrap(delivered[0], f.binding, f.b, f.list.body.connector);
    expect(first.operation).toBe("join_status");
    expect(first.body.approval).toEqual(approval);
    wire.verifyCodeMessage("commit-receipt", first.body.receipt, f.list.body.connector.sign_key);
    const pre = delivered.find(e => e.header.recipients[0].id === f.a.device.id &&
      e.header.recipients[0].key_id === f.a.device.key_id);
    expect(!!pre).toBe(negotiated);
    if (pre) {
      const receipt = openBootstrap(pre, f.binding, f.a, f.list.body.connector).body;
      wire.verifyCodeMessage("commit-receipt", receipt.receipt, f.list.body.connector.sign_key);
      expect(receipt.list).toEqual(next);
    }
    expect(f.status().receipt.body.list_hash).toBe(wire.codeHash(next));
    const replay = f.store.entries<any>(f.binding, "code_notifications");
    expect(replay.some(row => row.value.envelope.header.recipients[0].id === f.b.device.id)).toBe(true);
    expect(replay.some(row => row.value.envelope.header.recipients[0].id === f.a.device.id &&
      row.value.envelope.header.recipients[0].key_id === next.body.devices.find(d => d.id === f.a.device.id)!.key_id)).toBe(true);
  } finally { await transport.close(); f.close(); }
});

test.each([false, true])("owner publication leads catch-up without dropping reads, terminal=%s", async terminal => {
  const f = setup(), order: string[] = [];
  const channel = {
    revision: 6 as const, synchronize: async () => { order.push("read_catchup"); },
    synchronizeMetadata: async () => { order.push("metadata"); },
    register: async () => {}, retire: async () => {}, offer: async () => {},
    listen: () => () => {},
    pair: async (_pair: string, envelope: any) => {
      order.push(openBootstrap(envelope, f.binding,
        envelope.header.recipients[0].id === f.a.device.id ? f.a : f.b,
        f.self.device).operation);
    },
  };
  const transport = new E2EAppTransport(f.store, f.binding, f.self,
    { send: async () => { order.push("app_publish"); },
      receive: async () => { throw Error("unexpected_receive"); }, close: async () => {} },
    code => f.logs.push(code), { pairing: f.sessions, membership: f.membership,
      trustedAddCode: channel, pairOffers: { url: "wss://mail.test/e2e/v1", deliver: () => {} } });
  transport.attach({ authorize: () => {} } as any);
  try {
    await transport.initializeTrustedAddCode();
    f.store.put(f.binding, "trusted_add_code_owner_pass_capable", f.a.device.id, true);
    f.store.put(f.binding, "trusted_add_code_progress_capable", f.a.device.id, true);
    f.toApproved(); f.stage();
    if (terminal) f.cancel("user_cancelled");
    transport.transient(f.binding, { type: "queued_app_work" });
    order.length = 0;
    await transport.flush();
    expect(order[0]).toBe("metadata");
    const evidence = terminal ? "terminal_result" : "owner_plan";
    expect(order.indexOf(evidence)).toBeGreaterThan(0);
    expect(order.indexOf(evidence)).toBeLessThan(order.indexOf("app_publish"));
    expect(order.indexOf("app_publish")).toBeLessThan(order.indexOf("read_catchup"));
    expect(order.filter(x => x === "read_catchup")).toHaveLength(1);
    if (!terminal) expect(order).toContain("owner_status");
    expect(f.store.entries(f.binding, "code_plan_notifications")).toHaveLength(terminal ? 0 : 1);
  } finally { await transport.close(); f.close(); }
});

function causalPackets(f: ReturnType<typeof setup>, invalidProof = false) {
  f.redeem(); f.challenge();
  const ready = wire.signCodeMessage("ready", { ...version, pair_id: f.pairId, offer_hash: wire.codeHash(f.offer), transcript_hash: wire.codeHash(f.transcript), device_id: f.b.device.id, displayed: true }, f.b.signing);
  const comparison = wire.signCodeMessage("joiner-comparison", { ...wire.comparisonContext(f.offer, f.transcript), sas_commitment: f.offer.body.sas_commitment, confirmation_action_id: id() }, f.b.signing);
  return [
    ["proof", invalidProof ? { ...f.proof, device_proof: "00".repeat(32) } : f.proof, "ff"],
    ["ready", ready, "11"], ["comparison", comparison, "22"],
  ].map(([operation, body, prefix]) => {
    // Fix only the envelope ID; all encryption/signatures remain real.
    const rng = spyOn(connectorCrypto, "random").mockImplementationOnce(() => unhex((prefix as string).repeat(16)));
    try { return { type: "pair" as const, pair_id: f.pairId, envelope: f.envelope(operation as string, body) }; }
    finally { rng.mockRestore(); }
  });
}

test.each([false, true])("hosted bootstrap drains proof/readiness/comparison in arrival order, restart=%s", async restart => {
  const f = setup();
  try {
    const packets = causalPackets(f);
    for (const packet of packets) f.store.put(f.binding, "hosted_pair_inbox", packet.envelope.header.id, packet);
    // Replayed proof must stay before readiness despite its larger random ID.
    f.store.put(f.binding, "hosted_pair_inbox", packets[0]!.envelope.header.id, packets[0]);
    if (restart) f.restart();
    await bootstrapInbox(f).drainPairs();
    const status = f.status();
    expect(status.state).toBe("joiner_confirmed");
    expect(status.proof).not.toBeNull(); expect(status.readiness).not.toBeNull(); expect(status.comparison).not.toBeNull();
    expect(f.store.entries(f.binding, "hosted_pair_inbox")).toHaveLength(0);
    expect(f.logs).not.toContain("trusted_add_bootstrap_failed");
    expect(f.logs.filter(code => code === "trusted_add_bootstrap_ok")).toHaveLength(3);
  } finally { f.close(); }
});

test("hosted bootstrap retains early readiness/comparison until proof arrives", async () => {
  const f = setup();
  try {
    const [proof, ready, comparison] = causalPackets(f);
    for (const packet of [ready!, comparison!]) f.store.put(f.binding, "hosted_pair_inbox", packet.envelope.header.id, packet);
    await bootstrapInbox(f).drainPairs();
    expect(f.store.entries(f.binding, "hosted_pair_inbox")).toHaveLength(2);
    expect(f.logs).toContain("trusted_add_bootstrap_prerequisite_missing");
    f.restart();
    f.store.put(f.binding, "hosted_pair_inbox", proof!.envelope.header.id, proof);
    await bootstrapInbox(f).drainPairs();
    await bootstrapInbox(f).drainPairs();
    expect(f.status().state).toBe("joiner_confirmed");
    expect(f.store.entries(f.binding, "hosted_pair_inbox")).toHaveLength(0);
  } finally { f.close(); }
});

test("hosted bootstrap upgrade recovers a legacy queue sorted before proof", async () => {
  const f = setup();
  try {
    for (const packet of causalPackets(f)) f.store.put(f.binding, "hosted_pair_inbox", packet.envelope.header.id, packet);
    // Model 0.3.4: encrypted state rows exist, but no arrival metadata does.
    f.store.db.exec("DROP TABLE e2e_hosted_pair_inbox; DELETE FROM e2e_migrations WHERE version=4;");
    f.restart();
    expect(f.store.entries(f.binding, "hosted_pair_inbox").map(r => r.id)).toEqual(["11", "22", "ff"].map(prefix => prefix.repeat(16)));
    await bootstrapInbox(f).drainPairs();
    expect(f.store.entries(f.binding, "hosted_pair_inbox")).toHaveLength(2);
    await bootstrapInbox(f).drainPairs();
    expect(f.status().state).toBe("joiner_confirmed");
    expect(f.store.entries(f.binding, "hosted_pair_inbox")).toHaveLength(0);
    expect(f.logs).toContain("trusted_add_bootstrap_prerequisite_missing");
  } finally { f.close(); }
});

test("hosted bootstrap rejects invalid proof and drops terminal frames with diagnostics", async () => {
  const f = setup();
  try {
    const [proof, ready] = causalPackets(f, true);
    f.store.put(f.binding, "hosted_pair_inbox", ready!.envelope.header.id, ready);
    await bootstrapInbox(f).drainPairs();
    expect(f.store.entries(f.binding, "hosted_pair_inbox")).toHaveLength(1);
    f.store.put(f.binding, "hosted_pair_inbox", proof!.envelope.header.id, proof);
    await bootstrapInbox(f).drainPairs();
    expect(f.status().state).toBe("failed");
    await bootstrapInbox(f).drainPairs();
    expect(f.store.entries(f.binding, "hosted_pair_inbox")).toHaveLength(0);
    expect(f.logs).toContain("trusted_add_bootstrap_failed");
    expect(f.logs).toContain("boot_error_invalid_signature");
  } finally { f.close(); }
});

test("hosted bootstrap expires a frame whose prerequisite never arrives", async () => {
  const f = setup();
  try {
    const [, ready] = causalPackets(f);
    f.store.put(f.binding, "hosted_pair_inbox", ready!.envelope.header.id, ready);
    await bootstrapInbox(f).drainPairs();
    expect(f.store.entries(f.binding, "hosted_pair_inbox")).toHaveLength(1);
    f.time.wall += 600000; f.time.mono += 600000;
    await bootstrapInbox(f).drainPairs();
    expect(f.store.entries(f.binding, "hosted_pair_inbox")).toHaveLength(0);
    expect(f.logs).toContain("trusted_add_bootstrap_failed");
    expect(f.logs).toContain("boot_error_pair_expired");
  } finally { f.close(); }
});

test.each(["cancel", "expiry"])("r6 %s retires the ticket and permits immediate fresh offers across restart", terminal => {
  const f = setup();
  try {
    if (terminal === "cancel") f.cancel("user_cancelled");
    else { f.time.wall += 600000; f.time.mono += 600000; f.code.sweep(); }
    const oldState = terminal === "cancel" ? "cancelled" : "expired";
    expect(f.status().state).toBe(oldState);
    expect(f.logs).toContain(`trusted_add_code_terminal_${oldState}`);
    f.restart();
    for (let i = 0; i < 3; i++) {
      const request = { ...f.request, clientActionId: id(), record_id: id(), record_salt: id() };
      const next = f.code.offer(f.a.device.id, f.ownerRequest(request), "wss://mail.test/e2e/v1");
      expect(next.pair_id).not.toBe(f.pairId);
      const result = openBootstrap(next.envelope, f.binding, f.a, f.self.device).body;
      expect(result.ticket.ticket_id).not.toBe(f.ticket.ticket_id);
      expect(f.code.routes()).toHaveLength(1);
      f.code.cancel(f.a.device.id, { pair_id: next.pair_id, clientActionId: request.clientActionId, reason: "user_cancelled" });
    }
    expect(() => f.code.redeem(f.packet)).toThrow(terminal === "cancel" ? "pair_used" : "pair_expired");
    expect(f.logs).toContain(terminal === "cancel" ? "trusted_add_code_ticket_failed" : "trusted_add_code_ticket_timed_out");
    expect(f.store.list(f.binding)).toEqual(f.list);
  } finally { f.close(); }
});

test("r6 ticket first valid redeemer wins, exact loss retry survives restart; changed endpoint cannot decrypt", async () => {
  const f = setup();
  try {
    const other = createIdentity(), second = f.ticketPacket(other);
    const results = await Promise.allSettled([Promise.resolve().then(() => f.code.redeem(f.packet)), Promise.resolve().then(() => f.code.redeem(second))]);
    expect(results.map(r => r.status)).toEqual(["fulfilled", "rejected"]);
    const result = f.redeem();
    const row = f.store.get<any>(f.binding, "code_pair", f.pairId);
    expect(row.ticket_seed).toBeNull(); expect(row.ticket).toBeNull();
    f.restart(); expect(f.code.redeem(f.packet)).toEqual(result);
    const ctx = wire.ticketHpkeContext("result", f.offer.body.ticket_hash, result.header);
    expect(() => hpkeOpen(other.encryption, unhex(result.enc), ctx.info, ctx.aad, unhex(result.ciphertext))).toThrow();
    expect(f.logs).toContain("trusted_add_code_ticket_failed");
  } finally { f.close(); }
});

test("r6 repeated non-consuming polls preserve ticket attempts across restart", async () => {
  const f = setup();
  const invalid = f.ticketPacket(f.b, {}, hex(random(32)));
  let packets = [invalid], selected: any;
  const open = spyOn(connectorCrypto, "hpkeOpen");
  function channel() {
    const ch = new MailboxTrustedAddCodeChannel(async frame => {
      const reply = frame.type === "add_code_ticket_register" ? { type: "add_code_ticket_registered", ticket_id: frame.ticket_id }
        : frame.type === "add_code_ticket_poll" ? { type: "add_code_ticket_packets", ticket_id: frame.ticket_id, packets: packets.map(packet => ({ packet_hash: wire.codeHash(packet), packet })) }
        : frame.type === "add_code_ticket_result" ? (selected = frame.packet, { type: "add_code_ticket_result_stored", ticket_id: f.ticket.ticket_id })
        : { type: "add_code_read_requests", requests: [] };
      queueMicrotask(() => ch.receive(reply));
    }, code => f.logs.push(code));
    ch.listen({ ticket: packet => f.code.redeem(packet), status: r => f.code.joinStatus(r), snapshot: () => ({ statuses: [], plans: [] }), read: (kind, endpoint, request) => f.code.readResult(kind, endpoint, request), evidence: r => f.code.evidence(r) });
    return ch;
  }
  let ch = channel();
  try {
    await ch.register(f.code.routes()[0]!);
    for (let i = 0; i < 72; i++) {
      if (i === 36) { ch.close(); f.restart(); ch = channel(); await ch.register(f.code.routes()[0]!); }
      await ch.synchronize(true);
      f.time.wall += 5000; f.time.mono += 5000;
    }
    const rejectedOpens = open.mock.calls.length;
    packets = [invalid, f.packet];
    await ch.synchronize(true);
    expect(selected).toBeDefined();
    expect(rejectedOpens).toBe(1);
    const ctx = wire.ticketHpkeContext("result", f.offer.body.ticket_hash, selected.header);
    expect(unpad(hpkeOpen(f.b.encryption, unhex(selected.enc), ctx.info, ctx.aad, unhex(selected.ciphertext))).body.offer).toEqual(f.offer);
    expect(f.logs).toContain("trusted_add_code_ticket_failed");
    expect(f.logs).toContain("trusted_add_code_channel_unavailable");
    expect(f.logs).toContain("trusted_add_code_ticket_rejected_cached");
  } finally { ch.close(); open.mockRestore(); f.close(); }
});

test.each([false, true])("r6 delayed predecessor-key abort returns committed winner after rotation, restart=%s", restart => {
  const f = setup();
  try {
    f.toApproved(); const plan = f.stage();
    f.membership.propose(f.a.device.id, plan.plan_id, f.proposal(plan.plan_id).proposal);
    const abort = f.envelope("abort", wire.signCodeMessage("abort", { ...version, pair_id: f.pairId, offer_hash: wire.codeHash(f.offer), transcript_hash: wire.codeHash(f.transcript), reason: "sas_mismatch" }, f.b.signing));
    const oldSeed = f.self.encryption;
    const next = f.successor(plan.plan_id); f.membership.commit(plan.plan_id, next);
    // The transport activates the newly persisted identity immediately at commit.
    oldSeed.fill(0); const fresh = loadIdentity(f.store, f.binding);
    f.self.device = fresh.device; f.self.encryption = fresh.encryption;
    if (restart) f.restart();
    expect(f.self.device.key_id).not.toBe(abort.header.recipients[0]!.key_id);
    expect(f.store.get(f.binding, "staged_key", plan.plan_id)).toBeNull();
    const response = f.sessions.receive(f.pairId, abort)!;
    const payload = openBootstrap(response, f.binding, f.b, f.self.device);
    expect(payload.operation).toBe("join_status");
    expect(payload.body.request_id).toBe(abort.header.id);
    expect(payload.body.state).toBe("committed");
    expect(payload.body.list).toEqual(next);
    expect(payload.body.receipt).toEqual(f.status().receipt);
    expect(payload.body.terminal).toBeNull();
    expect(f.logs).toContain("trusted_add_code_terminal_retry_ok");
    // The real relay replays retained requests at every connector reconnect.
    // A fresh seal each time consumes another frozen bootstrap packet slot.
    expect(f.sessions.receive(f.pairId, abort)).toEqual(response);
    f.restart();
    expect(f.sessions.receive(f.pairId, abort)).toEqual(response);
    wire.verifyCodeMessage("commit-receipt", payload.body.receipt, f.self.device.sign_key);
    expect(() => openBootstrap(response, f.binding, f.a, f.self.device)).toThrow();
    expect(() => f.sessions.receive(f.pairId, { ...abort, signature: "00".repeat(64) })).toThrow("invalid_signature");
    const currentAbort = f.envelope("abort", wire.signCodeMessage("abort", { ...version, pair_id: f.pairId, offer_hash: wire.codeHash(f.offer), transcript_hash: wire.codeHash(f.transcript), reason: "user_cancelled" }, f.b.signing));
    expect(openBootstrap(f.sessions.receive(f.pairId, currentAbort)!, f.binding, f.b, f.self.device).body.receipt).toEqual(payload.body.receipt);
    const changed = { ...abort, header: { ...abort.header, time: abort.header.time + 1 } };
    const { signature: _signature, ...unsigned } = changed;
    changed.signature = hex(sign(f.b.signing, cat(domain("envelope"), C(unsigned))));
    expect(() => f.sessions.receive(f.pairId, changed)).toThrow("idempotency_conflict");
    expect(f.logs).toContain("trusted_add_code_error_conflict");
    for (let i = 0; i < 14; i++) {
      f.sessions.receive(f.pairId, bootstrapEnvelope(f.binding, {}, f.b, f.list.body.connector));
    }
    expect(() => f.sessions.receive(f.pairId, bootstrapEnvelope(f.binding, {}, f.b, f.list.body.connector))).toThrow("limit_exceeded");
    expect(f.logs).toContain("trusted_add_code_error_limit");
    // Replays still succeed after the bounded unique-request cache is full.
    expect(f.sessions.receive(f.pairId, abort)).toEqual(response);
    const stranger = createIdentity();
    const unrelated = bootstrapEnvelope(f.binding, {}, stranger, f.list.body.connector);
    expect(() => f.sessions.receive(f.pairId, unrelated)).toThrow();
    const wrongTarget = bootstrapEnvelope(f.binding, {}, f.b, createIdentity().device);
    expect(() => f.sessions.receive(f.pairId, wrongTarget)).toThrow();
    expect(f.logs).toContain("trusted_add_code_pair_failed");
  } finally { f.close(); }
});

test.each(["origin", "ciphertext", "proof"])("r6 rejected %s packet is remembered without spending subsequent verification work", kind => {
  const f = setup();
  try {
    const packet = kind === "proof" ? f.ticketPacket(f.b, {}, hex(random(32))) : structuredClone(f.packet);
    if (kind === "origin") packet.header.origin = "https://other.test";
    if (kind === "ciphertext") packet.ciphertext = "00".repeat(4112);
    expect(() => f.code.redeem(packet)).toThrow();
    f.restart();
    for (let i = 0; i < 65; i++) expect(() => f.code.redeem(packet)).toThrow();
    f.redeem(); expect(f.status().state).toBe("joining");
    expect(f.logs).toContain("trusted_add_code_ticket_rejected_cached");
  } finally { f.close(); }
});

test("r6 ticket storage failure remains retryable and never becomes a rejected packet", () => {
  const f = setup(), put = f.store.put.bind(f.store);
  const fault = spyOn(f.store, "put").mockImplementation((binding, kind, id, value) => {
    if (kind === "code_pair") throw Error("storage_overflow");
    return put(binding, kind, id, value);
  });
  try {
    expect(() => f.code.redeem(f.packet)).toThrow("storage_overflow");
    fault.mockRestore(); f.restart();
    expect(f.store.get(f.binding, "code_ticket_rejected", f.ticket.ticket_id)).toBeNull();
    f.redeem(); expect(f.status().state).toBe("joining");
    expect(f.logs).toContain("trusted_add_code_ticket_failed");
  } finally { fault.mockRestore(); f.close(); }
});

test.each(["wrong owner", "wrong A", "stale head", "wrong role", "changed action"])("r6 offer refuses %s", scenario => {
  const f = setup();
  try {
    let body: any = f.ownerRequest(), sender = f.a.device.id;
    if (scenario === "wrong owner") body = f.ownerRequest(f.request, random(32));
    if (scenario === "wrong A") sender = f.b.device.id;
    if (scenario === "stale head") body = f.ownerRequest({ ...f.request, clientActionId: id(), record_id: id(), record_salt: id(), list_hash: "00".repeat(32) });
    if (scenario === "wrong role") body = { ...body, request: { ...f.request, admin: true } };
    if (scenario === "changed action") body = f.ownerRequest({ ...f.request, record_salt: id() });
    expect(() => f.code.offer(sender, body, "wss://mail.test/e2e/v1")).toThrow(scenario === "stale head" ? "stale_epoch" : undefined);
    expect(f.logs).toContain("trusted_add_code_offer_failed");
    expect(f.code.offer(f.a.device.id, f.ownerRequest(), "wss://mail.test/e2e/v1")).toEqual(f.offered);
  } finally { f.close(); }
});

test("r6 invalid ticket cannot reserve or terminate; readiness is distinct from comparison and owner approval", () => {
  const f = setup();
  try {
    expect(() => f.code.redeem(f.ticketPacket(f.b, {}, hex(random(32))))).toThrow();
    expect(f.status().state).toBe("offered");
    f.redeem(); f.challenge(); f.prove();
    expect(() => f.receive("ready", wire.signCodeMessage("ready", { ...version, pair_id: f.pairId, offer_hash: wire.codeHash(f.offer), transcript_hash: wire.codeHash(f.transcript), device_id: f.b.device.id, displayed: true }, f.a.signing))).toThrow();
    f.readiness();
    const early = wire.signCodeMessage("approve", { ...wire.comparisonContext(f.offer, f.transcript), b_confirmation_hash: "00".repeat(32), approval_action_id: id(), issued: f.time.wall }, f.owner);
    expect(() => f.code.approve(f.a.device.id, { clientActionId: early.body.approval_action_id, approval: early })).toThrow("comparison_required");
    expect(() => f.stage()).toThrow("comparison_required");
    expect(f.status().state).toBe("comparing"); f.compare();
    expect(f.status().state).toBe("joiner_confirmed");
    expect(() => f.sessions.confirmConsole(f.pairId, true)).toThrow("downgrade_refused");
    expect(() => f.sessions.confirmConsole(f.pairId, false)).toThrow("downgrade_refused");
    expect(() => f.sessions.sas(f.pairId)).toThrow("downgrade_refused");
    expect(() => f.sessions.receive(f.pairId, bootstrapEnvelope(f.binding, { kind: "pair", operation: "confirm", body: {} }, f.b, f.self.device))).toThrow();
    f.approve(); expect(f.status().state).toBe("approved");
    expect(f.logs).toContain("trusted_add_code_approval_failed");
  } finally { f.close(); }
});

test("r6 commitment precedes B nonce, hello is immutable across restart, wrong B and TH fail", () => {
  const f = setup();
  try {
    const initial = f.store.get<any>(f.binding, "code_pair", f.pairId);
    wire.verifyCommitment(f.offer, initial.connector_nonce);
    expect(initial.transcript).toBeNull(); f.redeem(); const h = f.challenge();
    f.restart(); expect(f.sessions.receive(f.pairId, h.packet)).toEqual(h.result);
    expect(() => f.receive("hello", { ...h.hello, device_nonce: hex(random(32)) })).toThrow("idempotency_conflict");
    expect(() => f.sessions.receive(f.pairId, f.envelope("hello", h.hello, createIdentity()))).toThrow();
    expect(f.status().state).toBe("joining");
    const p = { ...f.proof, transcript: { ...f.transcript, transcript: { ...f.transcript.transcript, device_nonce: hex(random(32)) } } };
    expect(() => f.receive("proof", p)).toThrow(); f.restart();
    expect(f.status().state).toBe("failed"); expect(f.logs).toContain("trusted_add_code_terminal_failed");
    expect(f.store.get<any>(f.binding, "code_pair", f.pairId).offer).toBeNull();
  } finally { f.close(); }
});

test.each(["device", "owner", "requester", "transcript", "comparison"])("r6 owner approval rejects wrong %s", kind => {
  const f = setup();
  try {
    f.redeem(); f.challenge(); f.prove(); f.readiness(); f.compare();
    const change = kind === "device" ? { device: createIdentity().device } : kind === "owner" ? { owner_key: hex(publicKey("Ed25519", random(32))) } : kind === "requester" ? { requester: f.b.device.id } : kind === "transcript" ? { transcript_hash: hex(random(32)) } : { b_confirmation_hash: hex(random(32)) };
    const approval = wire.signCodeMessage("approve", f.approvalBody(change), f.owner);
    expect(() => f.code.approve(f.a.device.id, { clientActionId: approval.body.approval_action_id, approval })).toThrow();
    expect(f.logs).toContain("trusted_add_code_approval_failed"); expect(f.status().state).toBe("joiner_confirmed");
  } finally { f.close(); }
});

test("r6 offline survivor stays pending; committed receipts survive rotation, expiry and restart", () => {
  const f = setup();
  try {
    f.toApproved(); const p = f.stage();
    expect(f.status().missing_survivors).toEqual([f.a.device.id]);
    expect(() => f.successor(p.plan_id)).toThrow();
    const connectorProposal = p.proposals[0].body;
    const silentlyRemoved = signList({ ...f.list.body, epoch: 2, previous: p.previous, connector: { ...f.self.device, key_id: connectorProposal.key_id, enc_key: connectorProposal.enc_key }, devices: [f.b.device] }, "owner", f.owner);
    expect(() => f.membership.commit(p.plan_id, silentlyRemoved)).toThrow("revision_conflict");
    expect(f.status().missing_survivors).toEqual([f.a.device.id]);
    const q = f.proposal(p.plan_id); f.membership.propose(f.a.device.id, p.plan_id, q.proposal);
    const next = f.successor(p.plan_id);
    f.membership.commit(p.plan_id, next, f.a.device.id);
    const receipt = f.status().receipt;
    wire.verifyCodeMessage("commit-receipt", receipt, f.self.device.sign_key);
    expect(receipt.body.b_confirmation_hash).toBe(wire.codeHash(f.comparison));
    expect(receipt.body.approval_hash).toBe(wire.codeHash(f.approval));
    f.time.wall += 1200001; f.time.mono += 1200001; f.restart();
    expect(f.self.device.enc_key).toBe(next.body.connector.enc_key);
    expect(f.joinStatus().receipt).toEqual(receipt);
    expect(f.cancel().receipt).toEqual(receipt); expect(f.status().terminal).toBeNull();
    expect(f.store.get(f.binding, "staged_key", p.plan_id)).toBeNull();
    expect(f.store.entries(f.binding, "code_plan_notifications")).toEqual([]);
    expect(f.membership.commit(p.plan_id, next)).toEqual(next);
    const e = f.evidence(p.plan_id, "proposal"), ctx = wire.survivorHpkeContext(e.request);
    const result = unpad(hpkeOpen(q.seed, unhex(e.result.enc), ctx.info, ctx.aad, unhex(e.result.ciphertext)));
    expect(result.body.result).toBe("committed"); expect(result.body.receipt).toEqual(receipt);
    wire.verifyCodeMessage("survivor-evidence-result", result, f.self.device.sign_key);
  } finally { f.close(); }
});

test.each(["cancel", "abort", "expiry", "stale", "proof failure", "unknown boot", "suspend"])("r6 %s atomically retires staged plan, survives restart and preserves reconciliation", kind => {
  const f = setup();
  try {
    f.toApproved(); const p = f.stage(), q = f.proposal(p.plan_id); f.membership.propose(f.a.device.id, p.plan_id, q.proposal);
    const next = f.successor(p.plan_id);
    if (kind === "cancel") f.cancel();
    if (kind === "abort") f.receive("abort", wire.signCodeMessage("abort", { ...version, pair_id: f.pairId, offer_hash: wire.codeHash(f.offer), transcript_hash: wire.codeHash(f.transcript), reason: "sas_mismatch" }, f.b.signing));
    if (kind === "expiry") f.time.wall += 600000;
    if (kind === "suspend") { f.time.wall -= 50000; f.time.mono += 600000; }
    if (kind === "unknown boot") f.time.boot = "new-boot";
    if (kind === "stale") {
      const c = createIdentity(), a = createIdentity();
      f.store.install(signList({ ...f.list.body, epoch: 2, previous: wire.codeHash(f.list), connector: { ...f.self.device, key_id: c.device.key_id, enc_key: c.device.enc_key }, devices: [{ ...f.a.device, key_id: a.device.key_id, enc_key: a.device.enc_key }] }, "owner", f.owner), f.list.body.owner_key);
    }
    if (kind === "proof failure") expect(() => f.receive("proof", { ...f.proof, device_proof: "00".repeat(32) })).toThrow();
    f.code.sweep(); const terminal = f.status().terminal;
    expect(terminal).not.toBeNull(); f.restart();
    expect(f.status().terminal).toEqual(terminal);
    expect(f.membership.plan(p.plan_id).state).toBe("cancelled");
    expect(f.store.get(f.binding, "membership_active", p.previous)).toBeNull();
    expect(f.store.get(f.binding, "staged_key", p.plan_id)).toBeNull();
    expect(() => f.membership.commit(p.plan_id, next)).toThrow();
    expect(() => f.membership.stageConnector(p.plan_id)).toThrow();
    expect(() => f.code.redeem(f.packet)).toThrow();
    const e = f.evidence(p.plan_id), ctx = wire.survivorHpkeContext(e.request);
    const result = unpad(hpkeOpen(f.a.encryption, unhex(e.result.enc), ctx.info, ctx.aad, unhex(e.result.ciphertext)));
    expect(result.body.result).toBe("noncommitted"); expect(result.body.terminal).toEqual(terminal);
    wire.verifyTerminalReceipt(terminal, f.status().plan_binding, f.self.device.sign_key);
    const row = f.store.get<any>(f.binding, "code_pair", f.pairId);
    for (const field of ["offer", "ticket", "ticket_seed", "ticket_response", "connector_nonce"]) expect(row[field]).toBeNull();
    expect(f.logs.some(x => x.startsWith("trusted_add_code_terminal_"))).toBe(true);
  } finally { f.close(); }
});

test.each(["offer", "ticket", "challenge", "proof", "ready", "comparison", "approval", "stage", "cancel", "commit"])("r6 restart at durable %s boundary", boundary => {
  const f = setup();
  try {
    if (boundary !== "offer") {
      f.redeem();
      if (boundary !== "ticket") {
        f.challenge();
        if (boundary !== "challenge") {
          f.prove();
          if (boundary !== "proof") {
            f.readiness();
            if (boundary !== "ready") {
              f.compare();
              if (boundary !== "comparison") {
                f.approve();
                if (boundary !== "approval") {
                  const p = f.stage();
                  if (boundary === "cancel") f.cancel();
                  if (boundary === "commit") {
                    f.membership.propose(f.a.device.id, p.plan_id, f.proposal(p.plan_id).proposal);
                    f.membership.commit(p.plan_id, f.successor(p.plan_id));
                  }
                }
              }
            }
          }
        }
      }
    }
    const before = f.status(); f.restart(); expect(f.status()).toEqual(before);
    if (before.state === "cancelled") expect(() => f.code.redeem(f.packet)).toThrow();
    if (before.state === "committed") expect(f.joinStatus().receipt).toEqual(before.receipt);
  } finally { f.close(); }
});

test.each(["reservation", "terminal", "commit"])("r6 injected crash during %s transaction rolls back every boundary", boundary => {
  const f = setup();
  try {
    if (boundary !== "reservation") f.toApproved();
    const p = boundary === "reservation" ? null : f.stage();
    if (boundary === "commit") f.membership.propose(f.a.device.id, p!.plan_id, f.proposal(p!.plan_id).proposal);
    const next = boundary === "commit" ? f.successor(p!.plan_id) : null;
    const prior = f.store.get<any>(f.binding, "code_pair", f.pairId);
    const put = f.store.put.bind(f.store), fault = spyOn(f.store, "put");
    fault.mockImplementation((binding, kind, id, value) => {
      put(binding, kind, id, value);
      if (kind === (boundary === "reservation" ? "code_pair" : boundary === "terminal" ? "membership_plan" : "identity")) throw Error("simulated_crash");
    });
    expect(() => boundary === "reservation" ? f.code.redeem(f.packet) : boundary === "terminal" ? f.cancel() : f.membership.commit(p!.plan_id, next!)).toThrow();
    fault.mockRestore(); f.restart();
    expect(f.store.get(f.binding, "code_pair", f.pairId)).toEqual(prior);
    if (p) { expect(f.membership.plan(p.plan_id).state).toBe("staging"); expect(f.store.get(f.binding, "staged_key", p.plan_id)).not.toBeNull(); }
    expect(f.store.list(f.binding)).toEqual(f.list);
  } finally { f.close(); }
});

test("r6 survivor evidence rejects B, unknown proposal and wrong immutable context; logs exclude canaries", () => {
  const f = setup();
  try {
    f.toApproved(); const p = f.stage();
    expect(() => f.evidence(p.plan_id, "proposal")).toThrow();
    expect(() => f.evidence(p.plan_id, "predecessor", f.b)).toThrow();
    const e = f.evidence(p.plan_id), ctx = wire.survivorHpkeContext(e.request);
    expect(unpad(hpkeOpen(f.a.encryption, unhex(e.result.enc), ctx.info, ctx.aad, unhex(e.result.ciphertext))).body.result).toBe("pending");
    const wrong = wire.signCodeMessage("survivor-evidence-request", { ...e.request.body, pair_id: id() }, f.a.signing);
    expect(() => f.code.evidence(wrong)).toThrow();
    f.cancel();
    const needles = [f.ticket.ticket_key, f.offer.body.invitation.body.qr.secret, wire.codePairValues(f.transcript, f.offer.body.invitation.body.qr.secret).sas, wire.generateCode(), hex(f.b.encryption), hex(f.owner), JSON.stringify(f.offer)];
    const logs = f.logs.join(); for (const n of needles) expect(logs).not.toContain(n);
    expect(f.logs).toContain("trusted_add_code_evidence_failed");
    for (const code of f.logs) expect(code).toMatch(/^[a-z][a-z0-9_]{0,63}$/);
  } finally { f.close(); }
});

test("r6 encrypted negotiation gates every dependency and refuses unnegotiated creation", async () => {
  const f = await fixture();
  try {
    const pairing = new PairingSessions(f.store, f.binding, f.self), membership = new MembershipManager(f.store, f.binding, f.self, pairing);
    f.transport.services.pairing = pairing; f.transport.services.membership = membership;
    f.transport.services.pairOffers = { url: "https://127.0.0.1/e2e/v1", deliver: () => {} };
    const protocol = () => f.send("protocol", { maxVersion: 3, accept: [TRUSTED_ADD_CODE_CAPABILITY] });
    await f.transport.initializeTrustedAddCode();
    expect((await protocol()).body.capabilities).not.toContain(TRUSTED_ADD_CODE_CAPABILITY);
    expect((await f.send("trusted_add_offer", {})).body.code).toBe("upgrade_required");
    let handlers: any;
    const channel = { revision: 6 as const, synchronize: async () => {}, register: async () => {}, retire: async () => {}, offer: async () => {}, pair: async () => {}, listen: (h: any) => { handlers = h; return () => {}; } };
    f.transport.services.trustedAddCode = channel;
    await f.transport.initializeTrustedAddCode();
    expect(Object.keys(handlers).sort()).toEqual(["evidence", "read", "snapshot", "status", "ticket"]);
    expect((await protocol()).body.capabilities).toContain(TRUSTED_ADD_CODE_CAPABILITY);
    Object.defineProperty(pairing.code, "deadlineSupported", { configurable: true, value: false });
    expect((await protocol()).body.capabilities).not.toContain(TRUSTED_ADD_CODE_CAPABILITY);
    delete (pairing.code as any).deadlineSupported;
    (pairing as any).receive = undefined;
    expect((await protocol()).body.capabilities).not.toContain(TRUSTED_ADD_CODE_CAPABILITY);
    delete (pairing as any).receive;
    for (const method of ["prepare", "stageConnector", "propose", "commit", "cancel", "plan"]) {
      (membership as any)[method] = undefined;
      expect((await protocol()).body.capabilities).not.toContain(TRUSTED_ADD_CODE_CAPABILITY);
      delete (membership as any)[method];
    }
    for (const key of ["pairing", "membership", "pairOffers", "trustedAddCode"] as const) {
      const old = f.transport.services[key]; delete f.transport.services[key];
      expect((await protocol()).body.capabilities).not.toContain(TRUSTED_ADD_CODE_CAPABILITY);
      (f.transport.services as any)[key] = old;
    }
    for (const method of ["offer", "redeem", "receive", "approve", "authorized", "link", "committed", "sweep", "cancel", "status", "joinStatus", "evidence", "routes", "relaySnapshot", "readResult"]) {
      (pairing.code as any)[method] = undefined;
      expect((await protocol()).body.capabilities).not.toContain(TRUSTED_ADD_CODE_CAPABILITY);
      delete (pairing.code as any)[method];
    }
    for (const method of ["register", "retire", "offer", "pair", "listen", "synchronize"]) {
      const old = (channel as any)[method]; (channel as any)[method] = undefined;
      expect((await protocol()).body.capabilities).not.toContain(TRUSTED_ADD_CODE_CAPABILITY);
      (channel as any)[method] = old;
    }
    expect(f.codes).toContain("trusted_add_code_mode_disabled"); expect(f.codes).toContain("trusted_add_code_mode_enabled");
  } finally { await f.close(); }
// Every dependency is checked through real encrypted, durable round trips.
// This behaviour case measured 16.0 s under CPU load; it is not a speed gate.
}, 60_000);


test.each(["offer", "ticket", "hello", "proof", "ready", "comparison", "approval", "prepare", "stage", "cancel", "commit"])("r6 process death inside %s transaction preserves one recoverable state", async boundary => {
  const f = setup();
  try {
    const input: any = { path: f.path, key: hex(f.key), binding: f.binding, now: f.time.wall, mono: f.time.mono, clock: f.time.boot, sender: f.a.device.id, fault: "code_pair" };
    if (boundary === "offer") {
      input.operation = "offer"; input.fault = "code_action";
      input.request = f.ownerRequest({ ...f.request, clientActionId: id(), record_id: id(), record_salt: id() });
    } else if (boundary === "ticket") {
      input.operation = "ticket"; input.packet = f.packet;
    } else if (["hello", "proof", "ready", "comparison"].includes(boundary)) {
      f.redeem();
      input.operation = "pair"; input.pair_id = f.pairId;
      if (boundary === "hello") {
        f.receive("chain_request", { device: f.b.device, invitation_hash: wire.codeHash(f.offer.body.invitation), after_epoch: 0 });
        input.packet = f.envelope("hello", { pair_id: f.pairId, offer_hash: wire.codeHash(f.offer), invitation_hash: wire.codeHash(f.offer.body.invitation), sas_commitment: f.offer.body.sas_commitment, device: f.b.device, device_nonce: hex(random(32)) });
      } else {
        f.challenge();
        if (boundary === "proof") input.packet = f.envelope("proof", f.proof);
        else {
          f.prove();
          if (boundary === "ready") input.packet = f.envelope("ready", wire.signCodeMessage("ready", { ...version, pair_id: f.pairId, offer_hash: wire.codeHash(f.offer), transcript_hash: wire.codeHash(f.transcript), device_id: f.b.device.id, displayed: true }, f.b.signing));
          else {
            f.readiness();
            input.packet = f.envelope("comparison", wire.signCodeMessage("joiner-comparison", { ...wire.comparisonContext(f.offer, f.transcript), sas_commitment: f.offer.body.sas_commitment, confirmation_action_id: id() }, f.b.signing));
          }
        }
      }
    } else {
      f.redeem(); f.challenge(); f.prove(); f.readiness(); f.compare();
      if (boundary === "approval") {
        input.operation = "approve"; input.fault = "code_approval_action";
        const approval = wire.signCodeMessage("approve", f.approvalBody(), f.owner);
        input.request = { clientActionId: approval.body.approval_action_id, approval };
      } else {
        f.approve();
        if (boundary === "prepare") {
          input.operation = "prepare"; input.fault = "membership_plan";
          input.request = { clientActionId: id(), expectedEpoch: 1, remove: [], pair_id: f.pairId };
        } else {
          const p = f.membership.prepare(f.a.device.id, { clientActionId: id(), expectedEpoch: 1, remove: [], pair_id: f.pairId });
          input.plan_id = p.plan_id;
          if (boundary === "stage") { input.operation = "stage"; input.fault = "staged_key"; }
          else {
            f.membership.stageConnector(p.plan_id);
            if (boundary === "cancel") {
              input.operation = "cancel"; input.fault = "membership_plan";
              input.request = { pair_id: f.pairId, clientActionId: f.request.clientActionId, reason: "sas_mismatch" };
            } else {
              f.membership.propose(f.a.device.id, p.plan_id, f.proposal(p.plan_id).proposal);
              input.operation = "commit"; input.fault = "identity"; input.list = f.successor(p.plan_id);
            }
          }
        }
      }
    }
    const prior = f.store.get(f.binding, "code_pair", f.pairId);
    const plans = f.store.entries(f.binding, "membership_plan"), staged = f.store.entries(f.binding, "staged_key"), locks = f.store.entries(f.binding, "membership_active");
    const notices = f.store.entries(f.binding, "code_plan_notifications");
    const context = join(f.dir, "crash-input.json"); writeFileSync(context, JSON.stringify(input), { mode: 0o600 });
    const child = Bun.spawn([process.execPath, join(import.meta.dir, "trusted-add-code-crash.ts"), context], { stdout: "ignore", stderr: "ignore" });
    expect(await child.exited).toBe(91);
    f.restart();
    expect(f.store.get(f.binding, "code_pair", f.pairId)).toEqual(prior);
    expect(f.store.entries(f.binding, "membership_plan")).toEqual(plans);
    expect(f.store.entries(f.binding, "staged_key")).toEqual(staged);
    expect(f.store.entries(f.binding, "membership_active")).toEqual(locks);
    expect(f.store.entries(f.binding, "code_plan_notifications")).toEqual(notices);
    expect(f.store.list(f.binding)).toEqual(f.list);
  } finally { f.close(); }
});

// Scheduling both outcomes in each order exercises the same immediate SQLite
// lock used by independent ticket/status and App dispatch paths.
test.each(["cancel-first", "expiry-first", "commit-first"])("r6 durable terminal race: %s", async order => {
  const f = setup();
  try {
    f.toApproved(); const p = f.stage(); f.membership.propose(f.a.device.id, p.plan_id, f.proposal(p.plan_id).proposal);
    const next = f.successor(p.plan_id);
    const commit = () => f.membership.commit(p.plan_id, next);
    const terminate = () => order === "expiry-first" ? (f.time.wall += 600000, f.code.sweep()) : f.cancel();
    const calls = order === "commit-first" ? [commit, terminate] : [terminate, commit];
    await Promise.allSettled(calls.map(call => Promise.resolve().then(call)));
    const status = f.status(); f.restart(); expect(f.status()).toEqual(status);
    expect(!!status.receipt).toBe(order === "commit-first"); expect(!!status.terminal).toBe(order !== "commit-first");
    if (order === "commit-first") expect(f.self.device.enc_key).toBe(next.body.connector.enc_key);
    else expect(f.store.list(f.binding)).toEqual(f.list);
  } finally { f.close(); }
});

test("r6 backup refuses live bearer state; terminal checkpoint retains evidence with erased ticket keys", async () => {
  const { LocalSnapshots } = await import("../../src/ops/snapshots");
  const { LocalBackupStore } = await import("../../src/ops/backup-store");
  const { TestBackupCipher } = await import("../../src/ops/cipher");
  const f = setup();
  try {
    const exportDir = join(f.dir, "export"); mkdirSync(exportDir);
    // Put only a closed database in the export root, matching SnapshotBoundary.
    const { copyFileSync } = await import("node:fs"); copyFileSync(f.path, join(exportDir, "connector.sqlite"));
    const logs: string[] = [], snapshots = new LocalSnapshots(new LocalBackupStore(join(f.dir, "backups")), new TestBackupCipher(random(32)), c => logs.push(c));
    const scope = { bindingId: "b1", purpose: "portable" as const, dataFormat: 1, connectorState: exportDir, agentHomes: [] };
    await expect(snapshots.capture(scope, { withPaused: async (_id, fn) => fn() })).rejects.toThrow("backup_failed");
    expect(logs).toContain("backup.blocked");
    f.cancel(); copyFileSync(f.path, join(exportDir, "connector.sqlite"));
    const snapshot = await snapshots.capture(scope, { withPaused: async (_id, fn) => fn() });
    await snapshots.restore(snapshot, join(f.dir, "restored"));
    const db = new Database(join(f.dir, "restored", "connector", "connector.sqlite")), backup = new E2EStore(db, f.key);
    try {
      const saved = backup.get<any>(f.binding, "code_pair", f.pairId);
      expect(saved.terminal.body.state).toBe("cancelled");
      for (const field of ["offer", "ticket", "ticket_seed", "ticket_response"]) expect(saved[field]).toBeNull();
    } finally { backup.destroy(); db.close(); }
  } finally { f.close(); }
});

test("r6 reserves terminal capacity before admitting offers and releases only its own lock", () => {
  const f = setup();
  try {
    f.toApproved(); const p = f.stage();
    f.store.put(f.binding, "membership_active", p.previous, { plan_id: "11".repeat(16) });
    Object.defineProperty(f.store, "quota", { value: 3 * 1048576 });
    let count = 0;
    for (; count < 30; count++) {
      try { f.store.put(f.binding, "quota_test", String(count), { padding: "x".repeat(65500) }); }
      catch (error) { expect((error as Error).message).toBe("storage_overflow"); break; }
    }
    expect(count).toBeLessThan(30);
    const terminal = f.cancel().terminal;
    expect(terminal.body.state).toBe("cancelled");
    expect(f.store.get<any>(f.binding, "membership_active", p.previous).plan_id).toBe("11".repeat(16));
    expect(f.store.get(f.binding, "staged_key", p.plan_id)).toBeNull();
    f.restart(); expect(f.status().terminal).toEqual(terminal);
  } finally { f.close(); }
});


test("r6 another current admin cannot reuse the requesting endpoint's authority", () => {
  const f = setup(true);
  try {
    f.redeem(); f.challenge(); f.prove(); f.readiness(); f.compare();
    const approval = wire.signCodeMessage("approve", f.approvalBody(), f.owner);
    expect(() => f.code.approve(f.otherAdmin.device.id, { clientActionId: approval.body.approval_action_id, approval })).toThrow("forbidden");
    expect(() => f.code.status(f.otherAdmin.device.id, { clientActionId: id(), pair_id: f.pairId, offer_hash: wire.codeHash(f.offer) })).toThrow("forbidden");
    expect(() => f.code.cancel(f.otherAdmin.device.id, { pair_id: f.pairId, clientActionId: f.request.clientActionId, reason: "sas_mismatch" })).toThrow("forbidden");
    expect(f.status().state).toBe("joiner_confirmed");
  } finally { f.close(); }
});

test("r6 different offers cannot reuse record ID or salt, including after terminal restart", () => {
  const f = setup();
  try {
    f.cancel(); f.restart();
    for (const reused of ["record_id", "record_salt"] as const) {
      const request = { ...f.request, clientActionId: id(), record_id: id(), record_salt: id(), [reused]: f.request[reused] };
      expect(() => f.code.offer(f.a.device.id, f.ownerRequest(request), "wss://mail.test/e2e/v1")).toThrow("idempotency_conflict");
    }
    expect(f.logs).toContain("trusted_add_code_offer_failed");
  } finally { f.close(); }
});

test("r6 secret-bearing native exceptions produce only fixed diagnostic codes", () => {
  const f = setup();
  try {
    const canary = `PRIVATE-CODE-CANARY-${f.ticket.ticket_key}-${f.offer.body.invitation.body.qr.secret}`;
    const fault = spyOn(f.store, "reserve").mockImplementation(() => { throw Error(canary); });
    try {
      const request = { ...f.request, clientActionId: id(), record_id: id(), record_salt: id() };
      expect(() => f.code.offer(f.a.device.id, f.ownerRequest(request), "wss://mail.test/e2e/v1")).toThrow();
    } finally { fault.mockRestore(); }
    expect(f.logs).toContain("trusted_add_code_offer_failed");
    expect(f.logs).toContain("trusted_add_code_error_type_native");
    expect(f.logs.join()).not.toContain(canary);
    expect(f.logs.join()).not.toContain(f.ticket.ticket_key);
    expect(f.logs.join()).not.toContain(f.offer.body.invitation.body.qr.secret);
  } finally { f.close(); }
});

test("r6 invitation response clears its temporary HPKE plaintext after sealing", () => {
  const f = setup(), plains: Uint8Array[] = [], seal = connectorCrypto.hpkeSeal;
  const spy = spyOn(connectorCrypto, "hpkeSeal").mockImplementation((key, info, aad, plain) => {
    plains.push(plain); return seal(key, info, aad, plain);
  });
  try {
    f.redeem();
    expect(plains.filter(plain => plain.length === 32768)).toHaveLength(1);
    // Progress notices additionally wrap content keys; every temporary is wiped.
    expect(plains.every(plain => plain.every(byte => byte === 0))).toBe(true);
  } finally { spy.mockRestore(); f.close(); }
});

test("r6 every survivor gets a durable sealed PlanBinding and termination retires its notices", () => {
  const f = setup(true);
  try {
    f.toApproved(); f.stage();
    const notices = f.store.entries<any>(f.binding, "code_plan_notifications"), binding = f.status().plan_binding;
    expect(notices).toHaveLength(2);
    for (const peer of [f.a, f.otherAdmin]) {
      const row = notices.find(n => n.value.envelope.header.recipients[0].id === peer.device.id)!;
      const payload = openBootstrap(row.value.envelope, f.binding, peer, f.self.device);
      expect(payload).toEqual({ kind: version.extension, revision: 6, operation: "plan_binding", body: binding });
      wire.verifyCodeMessage("plan-binding", payload.body, f.self.device.sign_key);
    }
    f.restart(); expect(f.store.entries(f.binding, "code_plan_notifications")).toEqual(notices);
    f.cancel(); expect(f.store.entries(f.binding, "code_plan_notifications")).toEqual([]);
    f.restart(); expect(f.store.entries(f.binding, "code_plan_notifications")).toEqual([]);
  } finally { f.close(); }
});

test.each([false, true])("r6 terminal winner cannot be undone by an in-flight notice retry, delivery failure=%s", async fail => {
  const f = setup(); let delivered = false;
  const channel = {
    revision: 6 as const, synchronize: async () => {}, register: async () => {}, retire: async () => {}, offer: async () => {}, listen: () => () => {},
    pair: async () => {
      await Bun.sleep(1); delivered = true; f.cancel();
      if (fail) throw Error("mailbox_timeout_unknown");
    },
  };
  const transport = new E2EAppTransport(f.store, f.binding, f.self, { send: async () => {}, receive: async () => { throw Error("unexpected_receive"); }, close: async () => {} }, c => f.logs.push(c), {
    pairing: f.sessions, membership: f.membership, trustedAddCode: channel, pairOffers: { url: "wss://mail.test/e2e/v1", deliver: () => {} },
  });
  try {
    await transport.initializeTrustedAddCode(); f.toApproved(); const p = f.stage();
    if (fail) await expect(transport.flush()).rejects.toThrow("mailbox_timeout_unknown");
    else await transport.flush();
    expect(delivered).toBe(true);
    expect(f.logs).toContain(fail ? "trusted_add_code_notification_unknown" : "trusted_add_code_notification_queued");
    expect(f.store.entries(f.binding, "code_plan_notifications")).toEqual([]);
    expect(f.store.get(f.binding, "staged_key", p.plan_id)).toBeNull();
    await transport.close(); f.restart();
    expect(f.status().state).toBe("cancelled"); expect(f.store.entries(f.binding, "code_plan_notifications")).toEqual([]);
  } finally { await transport.close(); f.close(); }
});

test.each([false, true])("new cumulative evidence never inherits an older in-flight retry backoff, delivery failure=%s", async fail => {
  const f = setup(), proofs: boolean[] = [];
  let replaced = false;
  const channel = {
    revision: 6 as const, synchronize: async () => {}, register: async () => {},
    retire: async () => {}, offer: async () => {}, listen: () => () => {},
    pair: async (_pair: string, envelope: any) => {
      if (envelope.header.recipients[0].id !== f.a.device.id) return;
      const payload = openBootstrap(envelope, f.binding, f.a, f.self.device);
      if (payload.operation !== "owner_status" || payload.body.state !== "joining") return;
      proofs.push(payload.body.proof !== null);
      if (replaced) return;
      replaced = true;
      f.challenge(); f.prove();
      await Bun.sleep(1);
      if (fail) throw Error("mailbox_timeout_unknown");
    },
  };
  const transport = new E2EAppTransport(f.store, f.binding, f.self,
    { send: async () => {}, receive: async () => { throw Error("unexpected_receive"); }, close: async () => {} },
    code => f.logs.push(code), { pairing: f.sessions, membership: f.membership,
      trustedAddCode: channel, pairOffers: { url: "wss://mail.test/e2e/v1", deliver: () => {} } });
  transport.attach({ authorize: () => {} } as any);
  try {
    await transport.initializeTrustedAddCode();
    f.store.put(f.binding, "trusted_add_code_owner_pass_capable", f.a.device.id, true);
    f.store.put(f.binding, "trusted_add_code_progress_capable", f.a.device.id, true);
    f.redeem();
    if (fail) await expect(transport.flush()).rejects.toThrow("mailbox_timeout_unknown");
    else await transport.flush();
    const latest = f.store.entries<any>(f.binding, "code_progress_notifications")
      .find(row => row.value.envelope.header.recipients[0].id === f.a.device.id)!.value;
    expect(latest.wait).toBeUndefined();
    expect(f.logs).toContain(fail ? "trusted_add_code_notification_unknown" : "trusted_add_code_notification_queued");
    await transport.flush();
    expect(proofs).toEqual([false, true]);
  } finally { await transport.close(); f.close(); }
});

test("r6 obsolete terminal notices cannot prevent activation after a later signed rotation", async () => {
  const f = setup(), delivered: string[] = [];
  let transport: E2EAppTransport | undefined;
  try {
    f.toApproved(); const plan = f.stage();
    f.membership.propose(f.a.device.id, plan.plan_id, f.proposal(plan.plan_id).proposal);
    const next = f.successor(plan.plan_id); f.membership.commit(plan.plan_id, next);
    const pending = f.store.entries<any>(f.binding, "code_notifications");
    expect(pending).toHaveLength(2);
    // Retain the signed committed winner while A rotates again to revoke B.
    const aNext = { ...next.body.devices.find(d => d.id === f.a.device.id)!, key_id: id(), enc_key: hex(publicKey("X25519", random(32))) };
    const connectorSeed = random(32), connector = { ...next.body.connector, key_id: id(), enc_key: hex(publicKey("X25519", connectorSeed)) };
    const third = signList({ ...next.body, epoch: 3, previous: wire.codeHash(next), connector, devices: [aNext] }, "owner", f.owner);
    f.store.install(third, next.body.owner_key);
    saveIdentity(f.store, f.binding, { ...loadIdentity(f.store, f.binding), device: connector, encryption: connectorSeed });
    f.restart();
    const channel = {
      revision: 6 as const, synchronize: async () => {}, register: async () => {}, retire: async () => {}, offer: async () => {}, listen: () => () => {},
      pair: async (_pair: string, envelope: any) => {
        const target = envelope.header.recipients[0];
        if (target.id === f.a.device.id && target.key_id !== aNext.key_id) throw Error("forbidden");
        delivered.push(target.id);
      },
    };
    transport = new E2EAppTransport(f.store, f.binding, f.self, { send: async () => {}, receive: async () => { throw Error("unexpected_receive"); }, close: async () => {} }, code => f.logs.push(code), {
      pairing: f.sessions, membership: f.membership, trustedAddCode: channel, pairOffers: { url: "wss://mail.test/e2e/v1", deliver: () => {} },
    });
    await transport.initializeTrustedAddCode();
    expect(transport.trustedAddCodeEnabled).toBe(true);
    expect(delivered).toEqual([f.b.device.id]);
    expect(f.logs).toContain("trusted_add_code_notification_superseded");
    expect(f.store.entries<any>(f.binding, "code_notifications").every(row => row.value.envelope.header.recipients[0].id === f.b.device.id)).toBe(true);
    expect(f.status().receipt).not.toBeNull();
  } finally { await transport?.close(); f.close(); }
});

test("r6 relay reads repeat saved-key authorization and bootstrap grace, while committed member status survives", () => {
  const f = setup(true);
  try {
    f.toApproved(); const plan = f.stage(), proposal = f.proposal(plan.plan_id);
    f.membership.propose(f.a.device.id, plan.plan_id, proposal.proposal);
    const request = { type: "add_code_join_status", request: wire.signCodeMessage("join-status", { ...version, binding: f.binding, pair_id: f.pairId, offer_hash: wire.codeHash(f.offer), transcript_hash: wire.codeHash(f.transcript), device_id: f.b.device.id, request_id: id() }, f.b.signing) };
    const read = (kind: string, endpoint: string, frame: any, seed: Uint8Array) => {
      const result = f.code.readResult(kind, endpoint, frame);
      return unpad(hpkeOpen(seed, unhex(result.enc), cat(wire.E("status-response"), unhex(wire.codeHash(frame))), C(frame), unhex(result.ciphertext)));
    };
    expect(read("join_status", f.b.device.id, request, f.b.encryption).body.state).toBe("staging");
    expect(() => f.code.readResult("join_status", f.otherAdmin.device.id, request)).toThrow("forbidden");
    expect(() => f.code.readResult("join_status", f.b.device.id, { ...request, request: { ...request.request, signature: "00".repeat(64) } })).toThrow();
    expect(() => f.code.readResult("unknown", f.b.device.id, request)).toThrow("invalid_shape");
    const aFrame = { type: "add_code_status_fetch", pair_id: f.pairId, offer_hash: wire.codeHash(f.offer), request_id: id() };
    expect(() => f.code.readResult("a_status", f.otherAdmin.device.id, aFrame)).toThrow("forbidden");
    expect(() => f.code.readResult("member_status", f.b.device.id, aFrame)).toThrow("forbidden");
    const snapshot = f.code.relaySnapshot();
    expect(snapshot.statuses[0].joiner).toEqual(f.b.device);
    expect(snapshot.plans[0].survivors.find((s: any) => s.device.id === f.a.device.id).proposal_key).toBe(proposal.proposal.body.enc_key);
    f.membership.propose(f.otherAdmin.device.id, plan.plan_id, f.proposal(plan.plan_id, f.otherAdmin).proposal);
    f.membership.commit(plan.plan_id, f.successor(plan.plan_id));
    f.time.wall += 1200001; f.time.mono += 1200001;
    expect(() => f.code.readResult("join_status", f.b.device.id, request)).toThrow("forbidden");
    expect(read("member_status", f.b.device.id, aFrame, f.b.encryption).body.state).toBe("committed");
    expect(f.code.relaySnapshot().statuses).toEqual([]);
    expect(f.code.relaySnapshot().plans).toHaveLength(1);
    expect(f.logs).toContain("trusted_add_code_read_failed"); expect(f.logs).toContain("trusted_add_code_join_status_failed");
    for (const needle of [f.ticket.ticket_key, f.offer.body.invitation.body.qr.secret, hex(f.b.encryption)]) expect(f.logs.join()).not.toContain(needle);
  } finally { f.close(); }
});


test('peer transitions persist sealed wakeups without spending status reads', () => {
  const f = setup();
  try {
    const notices = () => f.store.entries<any>(f.binding, 'code_progress_notifications');
    const observed = (state: string) => {
      const rows = notices().filter(row => row.value.state === state);
      expect(rows.length).toBe(2);
      for (const row of rows) {
        const peer = row.value.envelope.header.recipients[0].id === f.a.device.id ? f.a : f.b;
        const opened = openBootstrap(row.value.envelope, f.binding, peer, f.list.body.connector).body;
        expect(opened).toEqual({ pair_id: f.pairId, offer_hash: wire.codeHash(f.offer) });
      }
    };
    f.redeem(); observed('joining');
    f.challenge(); f.prove(); f.readiness(); observed('comparing');
    f.compare(); observed('joiner_confirmed');
    const count = notices().length;
    f.redeem();
    expect(notices().length).toBe(count);
    f.approve(); observed('approved');
    expect(f.store.get(f.binding, 'code_budget', `status_${f.pairId}`)).toBeNull();
  } finally { f.close(); }
});


test('queued status work is serviced on the next one-second runtime tick', async () => {
  let now = 0, polls = 0;
  const clock = spyOn(performance, 'now').mockImplementation(() => now);
  let channel: MailboxTrustedAddCodeChannel;
  channel = new MailboxTrustedAddCodeChannel(async frame => {
    expect(frame.type).toBe('add_code_read_poll');
    polls++;
    channel.receive({ type: 'add_code_read_requests', requests: [] });
  }, () => {});
  channel.listen({ ticket: () => { throw Error('unexpected_ticket'); },
    status: () => { throw Error('unexpected_status'); },
    read: () => { throw Error('unexpected_read'); },
    evidence: () => { throw Error('unexpected_evidence'); },
    snapshot: () => ({ statuses: [], plans: [] }) });
  try {
    await channel.synchronize();
    now = 999; await channel.synchronize(); expect(polls).toBe(1);
    now = 1000; await channel.synchronize(); expect(polls).toBe(2);
  } finally { channel.close(); clock.mockRestore(); }
});


test.each([false, true])('progress notices require member support, negotiated=%s', async negotiated => {
  const f = setup(), delivered: string[] = [];
  const channel = { revision: 6 as const, synchronize: async () => {}, register: async () => {},
    retire: async () => {}, offer: async () => {}, listen: () => () => {},
    pair: async (_pair: string, envelope: any) => { delivered.push(envelope.header.recipients[0].id); } };
  const transport = new E2EAppTransport(f.store, f.binding, f.self,
    { send: async () => {}, receive: async () => { throw Error('unexpected_receive'); }, close: async () => {} },
    code => f.logs.push(code), { pairing: f.sessions, membership: f.membership,
      trustedAddCode: channel, pairOffers: { url: 'wss://mail.test/e2e/v1', deliver: () => {} } });
  try {
    await transport.initializeTrustedAddCode();
    f.store.put(f.binding, 'trusted_add_code_progress_capable', f.a.device.id, negotiated);
    f.redeem();
    await transport.flush();
    expect(delivered.includes(f.a.device.id)).toBe(negotiated);
    expect(delivered).toContain(f.b.device.id);
    if (!negotiated) expect(f.logs).toContain('trusted_add_code_progress_unnegotiated');
  } finally { await transport.close(); f.close(); }
});


test.each(["cancel", "commit", "legacy commit"])("r6 durable cleanup signals only enrollment completion: %s", async outcome => {
  const f = setup(), retired: any[] = [];
  let transport: E2EAppTransport | undefined;
  try {
    if (outcome === "cancel") { f.redeem(); f.cancel("user_cancelled"); }
    else {
      f.toApproved(); const plan = f.stage();
      f.membership.propose(f.a.device.id, plan.plan_id, f.proposal(plan.plan_id).proposal);
      f.membership.commit(plan.plan_id, f.successor(plan.plan_id));
    }
    const cleanup = f.store.get<any>(f.binding, "code_cleanup", f.pairId);
    expect(cleanup.completed).toBe(outcome !== "cancel");
    if (outcome === "legacy commit") {
      delete cleanup.completed;
      f.store.put(f.binding, "code_cleanup", f.pairId, cleanup);
    }
    f.restart();
    const channel = {
      revision: 6 as const, synchronize: async () => {}, register: async () => {},
      retire: async (route: any) => { retired.push(route); }, offer: async () => {},
      pair: async () => {}, listen: () => () => {},
    };
    transport = new E2EAppTransport(f.store, f.binding, f.self,
      { send: async () => {}, receive: async () => { throw Error("unexpected_receive"); }, close: async () => {} },
      code => f.logs.push(code), { pairing: f.sessions, membership: f.membership,
        trustedAddCode: channel, pairOffers: { url: "wss://mail.test/e2e/v1", deliver: () => {} } });
    await transport.initializeTrustedAddCode();
    expect(retired).toEqual([{ ticket_id: f.ticket.ticket_id, pair_id: f.pairId,
      expires: f.ticket.expires, completed: outcome !== "cancel" }]);
    expect(f.logs).toContain("trusted_add_code_cleanup_queued");
  } finally { await transport?.close(); f.close(); }
});

test.each([false, true])("r6 cleanup adapter forwards completion without changing ordinary close: %s", async completed => {
  const ticket_id = id(), frames: any[] = [];
  let channel: MailboxTrustedAddCodeChannel;
  channel = new MailboxTrustedAddCodeChannel(async frame => {
    frames.push(frame);
    channel.receive({ type: "add_code_ticket_closed", ticket_id });
  }, () => {});
  try {
    await channel.retire({ ticket_id, pair_id: id(), expires: Date.now() + 600000, completed });
    expect(frames).toEqual([{ type: "add_code_ticket_close", ticket_id,
      ...(completed ? { completed: true } : {}) }]);
  } finally { channel.close(); }
});

test('r6 provenance shares commit atomicity, survives exact replay, and stays off the v1 wire', () => {
  const f = setup();
  try {
    f.toApproved(); const plan = f.stage();
    f.membership.propose(f.a.device.id, plan.plan_id, f.proposal(plan.plan_id).proposal);
    const next = f.successor(plan.plan_id);
    const failed = spyOn(f.code, 'committed').mockImplementationOnce(() => { throw Error('commit_storage_unavailable'); });
    try {
      expect(() => f.membership.commit(plan.plan_id, next, f.a.device.id)).toThrow('commit_storage_unavailable');
      expect(f.store.list(f.binding)).toEqual(f.list);
      expect(f.store.get(f.binding, 'device_profile', f.b.device.id)).toBeNull();
      expect(f.status().receipt).toBeNull();
    } finally { failed.mockRestore(); }
    const before = Date.now();
    f.membership.commit(plan.plan_id, next, f.a.device.id);
    const profile = f.store.get<any>(f.binding, 'device_profile', f.b.device.id);
    expect(profile.added_by).toBe(f.a.device.id);
    expect(profile.added_at).toBeGreaterThanOrEqual(before);
    expect(profile.added_at).toBeLessThanOrEqual(Date.now());
    expect(f.store.deviceProfiles(f.binding).find(d => d.id === f.b.device.id)).toEqual({ id: f.b.device.id, added_at: profile.added_at });
    f.restart();
    f.membership.commit(plan.plan_id, next, f.a.device.id);
    expect(f.store.get(f.binding, 'device_profile', f.b.device.id)).toEqual(profile);
    expect(f.logs.join()).not.toContain(f.a.device.id);
    expect(f.logs.join()).not.toContain(f.b.device.id);
  } finally { f.close(); }
});

test('a live code sweep retains expiry checks without writing no-op diagnostics', () => {
  const f = setup();
  try {
    f.logs.length = 0;
    f.code.sweep();
    expect(f.logs).toEqual([]);
  } finally { f.close(); }
});
