// SPDX-License-Identifier: MIT
import { expect, spyOn, test } from "bun:test";
import { fixture } from "../hardening/fixtures";
import { hostedMailbox } from "../support/hosted-mailbox";
import { AppDevice, AppSocket } from "../support/app-device";
import { createIdentity, PairingSessions } from "../../src/e2e/pairing";
import { MembershipManager } from "../../src/e2e/membership";
import { WssMailboxClient } from "../../src/e2e/mailbox";
import { E2EAppTransport, TRUSTED_ADD_CODE_CAPABILITY } from "../../src/e2e/transport";
import { C, cat, hex, random, unhex } from "../../src/e2e/crypto";
import { bootstrapEnvelope, domain, openBootstrap } from "../../src/e2e/wire";
const ref = await import(new URL("../../../protocol/reference/ts/trusted-add-code.ts", import.meta.url).href);
const p = await import(new URL("../../../protocol/reference/ts/protocol.ts", import.meta.url).href);
const c = await import(new URL("../../../protocol/reference/ts/crypto.ts", import.meta.url).href);
const v = { extension: "trusted_add_code_v1", revision: 6 };
const id = () => hex(random(16));
async function until(predicate: () => boolean) {
  for (let i = 0; !predicate() && i < 1000; i++) await Bun.sleep(2);
  expect(predicate()).toBe(true);
}

/** The test endpoint's durable local comparison gate is separate from packets.
 * Reference verification alone cannot create the user's missing consent. */
class JoiningEndpoint {
  confirmed: string | null = null;
  rejected = false;
  installed: any = null;
  contentKeys: string[] = [];
  async accept(offer: any, transcript: any, comparison: any, approval: any, plan: any, receipt: any, list: any, predecessor: any) {
    await ref.verifyCodeMessage("commit-receipt", receipt, offer.body.invitation.body.qr.connector_sign);
    await p.verifyList(list, offer.body.invitation.body.owner_key, predecessor);
    const context = await ref.codeHash(transcript);
    if (this.rejected || this.confirmed !== context) return false;
    await ref.verifyComparison(comparison, offer, transcript, approval.body.issued);
    await ref.verifyApproval(approval, comparison, offer, transcript, approval.body.issued);
    await ref.verifyCodeMessage("plan-binding", plan, offer.body.invitation.body.qr.connector_sign);
    expect(receipt.body.transcript_hash).toBe(context);
    expect(receipt.body.b_confirmation_hash).toBe(await ref.codeHash(comparison));
    expect(receipt.body.approval_hash).toBe(await ref.codeHash(approval));
    expect(receipt.body.plan_binding_hash).toBe(await ref.codeHash(plan));
    expect(receipt.body.list_hash).toBe(await ref.codeHash(list));
    expect(list.body.devices.find((d: any) => d.id === transcript.transcript.device.id)).toEqual(transcript.transcript.device);
    this.installed = list; this.contentKeys.push(transcript.transcript.device.key_id); return true;
  }
}

test.each(["commit", "commit notice unknown", "counterfeit", "sas mismatch", "expiry", "cancel wins", "commit wins"])("r6 real relay: %s", async scenario => {
  const f = await fixture(), host = hostedMailbox(false, true), logs: string[] = [], b = createIdentity(), joining = new JoiningEndpoint();
  let client: WssMailboxClient | undefined, transport: E2EAppTransport | undefined, bootstrap: AppSocket | undefined, added: AppDevice | undefined;
  const a = await new AppDevice(host.url, host.cert, f.binding).init();
  a.device = f.phone.device; a.signing.set(f.phone.signing); a.encryption.set(f.phone.encryption); a.owner.set(f.owner); a.list = f.list;
  try {
    host.box.provision({ binding: f.binding, connector: f.self.device, expires: Date.now() + 600000 });
    client = await WssMailboxClient.connect(host.url, f.binding, f.self, undefined, host.cert);
    await client.send({ type: "register", list: f.list }); await client.receive(); await client.close();
    client = await WssMailboxClient.connect(host.url, f.binding, f.self, undefined, host.cert);
    expect(await client.negotiateTrustedAddCode(code => logs.push(code))).toBe(true);
    const pairing = new PairingSessions(f.store, f.binding, f.self, () => Date.now(), code => logs.push(code));
    transport = new E2EAppTransport(f.store, f.binding, f.self, client, code => logs.push(code), {
      pairing, membership: new MembershipManager(f.store, f.binding, f.self, pairing), trustedAddCode: client.trustedAddCode!,
      pairOffers: { url: host.url, deliver() {} }, ledger: f.ledger, requireWitness: true, ownerId: f.core.binding(f.binding).owner_id,
    });
    transport.attach(f.app); transport.enrollScope(a.device.id);
    await transport.initializeTrustedAddCode();
    await a.connect();
    const pairs: any[] = [], notices: any[] = [];
    let nextFrame = a.socket.next.bind(a.socket);
    a.socket.next = async () => { for (;;) { const frame = await nextFrame(); if (frame.type === "pair") pairs.push(frame); else if (frame.type === "add_code_notice") notices.push(frame); else return frame; } };
    await transport.flush(); await a.fetch();
    async function request(operation: string, body: unknown) {
      const sent = await a.send(operation, body); await transport!.poll(a.device.id, "connected_connector"); await transport!.flush();
      if (operation === "trusted_add_offer") pairs.push(await nextFrame());
      await a.fetch();
      const response = a.messages.find(m => m.request_id === sent.request_id);
      if (operation !== "trusted_add_offer") expect(response).toBeDefined(); return response;
    }
    expect((await request("protocol", { maxVersion: 3, accept: [TRUSTED_ADD_CODE_CAPABILITY] })).body.capabilities).toContain(TRUSTED_ADD_CODE_CAPABILITY);
    const genuine = await Bun.file(new URL("../../../protocol/vectors/trusted-add-code-v1.json", import.meta.url)).json();
    // In the counterfeit case the original genuine offer has expired and its
    // code is disclosed; the attacker issues fresh timestamps under its root.
    const typed = scenario === "counterfeit" ? genuine.code.canonical : await ref.generateCode(), origin = host.url.replace("wss:", "https:").replace("/e2e/v1", ""), parsed = await ref.parseCode(typed);
    const offerRequest = { ...v, origin, locator: parsed.locator, record_id: id(), record_salt: id(), binding: f.binding, requester: a.device.id, clientActionId: id(), epoch: 1, list_hash: await ref.codeHash(f.list), owner_key: f.list.body.owner_key, admin: false };
    const signedRequest = await ref.signCodeMessage("offer-request", offerRequest, a.owner);
    await request("trusted_add_offer", { request: offerRequest, owner_signature: signedRequest.signature });
    const offered = pairs.shift(), { offer, ticket } = openBootstrap(offered.envelope, f.binding, f.phone, f.self.device).body;
    const record = await ref.sealCodeRecord(typed, ticket);
    a.socket.send({ type: "add_code_put", record }); const stored = await a.socket.next(); expect(stored.type).toBe("add_code_stored");
    a.socket.send({ type: "add_code_put", record }); expect(await a.socket.next()).toEqual(stored);
    const post = async (operation: string, body: unknown) => {
      const response = await fetch(`${origin}/e2e/v6/add-code/${operation}`, { method: "POST", body: C(body), tls: { ca: host.cert } });
      return { status: response.status, body: await response.json() as any };
    };
    const fetched = await post("fetch", { locator: parsed.locator }); expect(fetched.status).toBe(200);
    const opened = await ref.openCodeRecord(typed, fetched.body.records[0], origin, Date.now()); expect(opened).toEqual(ticket);
    const header = { ...v, origin, ticket_id: opened.ticket_id, request_id: id() };
    const body = { ...header, ticket_hash: await ref.codeHash(opened), device: b.device, issued: opened.issued, expires: opened.expires };
    const proof = await ref.ticketRequestProof(opened.ticket_key, body), signed = await ref.signCodeMessage("ticket-redeem-signature", body, b.signing, proof);
    const ctx = ref.ticketHpkeContext("request", body.ticket_hash, header), seal = await c.hpkeSeal(unhex(opened.bootstrap_enc), ctx.info, ctx.aad, p.padded({ ...signed, proof }, 4096));
    const packet = { header, enc: hex(seal.enc), ciphertext: hex(seal.ct) };
    expect((await post("ticket", packet)).body).toEqual({ pending: true });
    await client.trustedAddCode!.synchronize(true);
    const ticketResult = (await post("ticket", packet)).body.packet;
    const rctx = ref.ticketHpkeContext("result", body.ticket_hash, header);
    const result = p.unpad(await c.hpkeOpen(b.encryption, unhex(ticketResult.enc), rctx.info, rctx.aad, unhex(ticketResult.ciphertext)));
    expect(result.mac).toBe(await ref.ticketResultMac(opened.ticket_key, result.body)); expect(result.body.offer).toEqual(offer);
    expect((await post("ticket", packet)).body.packet).toEqual(ticketResult);
    const connector = f.self.device;
    bootstrap = new AppSocket(host.url, host.cert, { binding: f.binding, endpoint: b.device.id, pair_id: offered.pair_id }); await bootstrap.opened();
    let pairTail = Promise.resolve(), handled = 0;
    client.subscribePairs(frame => {
      pairTail = pairTail.then(async () => {
        const response = pairing.receive(frame.pair_id, frame.envelope);
        if (response) await client!.send({ type: "pair", pair_id: frame.pair_id, envelope: response });
        handled++;
      });
    });
    const provisional = { ...f.list, body: { ...f.list.body, devices: [b.device] } };
    async function sendPair(operation: string, payload: unknown) {
      const previous = handled;
      const message = { kind: v.extension, revision: 6, operation, body: payload };
      let bucket = 1024; while (C(message).length + 4 > bucket) bucket *= 2;
      const envelope = await p.buildEnvelope({ v: 1, mode: "e2e_v1", binding: f.binding, epoch: 1, sender: b.device.id, seq: 1, id: id(), time: Date.now(), notify_class: "silent", bucket, nonce: hex(random(12)), recipients: [{ id: connector.id, key_id: connector.key_id }] }, message, provisional, b.signing);
      bootstrap!.send({ type: "pair", pair_id: offered.pair_id, envelope }); await until(() => handled > previous); await pairTail;
    }
    async function pairReply() { return p.openEnvelope((await bootstrap!.next()).envelope, b.device.id, b.encryption, provisional); }
    await sendPair("chain_request", { device: b.device, invitation_hash: await ref.codeHash(offer.body.invitation), after_epoch: 0 });
    const page = (await pairReply()).body; expect(page.lists).toEqual([f.list]); await p.verifyList(page.lists[0], offer.body.invitation.body.owner_key);
    const nonce = hex(random(32));
    await sendPair("hello", { pair_id: offered.pair_id, offer_hash: await ref.codeHash(offer), invitation_hash: await ref.codeHash(offer.body.invitation), sas_commitment: offer.body.sas_commitment, device: b.device, device_nonce: nonce });
    const challenge = (await pairReply()).body, transcript = challenge.transcript;
    await ref.verifyCodeTranscript(offer, transcript, b.device, nonce, Date.now());
    const values = await ref.codePairValues(transcript, offer.body.invitation.body.qr.secret);
    expect(challenge.connector_proof).toBe(values.connector_proof);
    await ref.verifyCodeMessage("pair-transcript", { body: transcript, signature: challenge.connector_signature }, connector.sign_key);
    await sendPair("proof", { ...challenge, device_proof: values.device_proof, device_signature: (await ref.signCodeMessage("pair-transcript", transcript, b.signing)).signature });
    await sendPair("ready", await ref.signCodeMessage("ready", { ...v, pair_id: offered.pair_id, offer_hash: await ref.codeHash(offer), transcript_hash: await ref.codeHash(transcript), device_id: b.device.id, displayed: true }, b.signing));
    const statusBody = { clientActionId: id(), pair_id: offered.pair_id, offer_hash: await ref.codeHash(offer) };
    expect((await request("trusted_add_status", statusBody)).body.state).toBe("comparing");
    if (scenario === "counterfeit") {
      expect(genuine.offer.body.invitation.body.qr.expires).toBeLessThan(Date.now());
      expect(offer.body.invitation.body.owner_key).not.toBe(genuine.offer.body.invitation.body.owner_key);
      // The relay has transported a freshly code-encrypted replacement ticket,
      // valid root/chain, commitment, ordered nonce reveal and exact B proofs.
      // A malicious connector can now fabricate its own owner-approved result.
      const comparison = await ref.signCodeMessage("joiner-comparison", { ...await ref.comparisonContext(offer, transcript), sas_commitment: offer.body.sas_commitment, confirmation_action_id: id() }, b.signing);
      const approval = await ref.signCodeMessage("approve", { ...await ref.comparisonContext(offer, transcript), b_confirmation_hash: await ref.codeHash(comparison), approval_action_id: id(), issued: Date.now() }, a.owner);
      const plan = await ref.signCodeMessage("plan-binding", { ...v, binding: f.binding, plan_id: id(), pair_id: offered.pair_id, offer_hash: await ref.codeHash(offer), invitation_hash: await ref.codeHash(offer.body.invitation), transcript_hash: await ref.codeHash(transcript), approval_hash: await ref.codeHash(approval), b_confirmation_hash: await ref.codeHash(comparison), predecessor_epoch: 1, predecessor_hash: await ref.codeHash(f.list), next_epoch: 2, device: b.device, expires: ticket.expires }, f.self.signing);
      const rotated = (d: any) => ({ ...d, key_id: id(), enc_key: hex(c.random(32)) });
      const list = await p.signList({ ...f.list.body, epoch: 2, previous: await ref.codeHash(f.list), connector: rotated(connector), devices: [rotated(a.device), b.device].sort((a: any,b: any) => a.id.localeCompare(b.id)) }, "owner", a.owner);
      const receipt = await ref.signCodeMessage("commit-receipt", { ...v, binding: f.binding, pair_id: offered.pair_id, offer_hash: await ref.codeHash(offer), invitation_hash: await ref.codeHash(offer.body.invitation), transcript_hash: await ref.codeHash(transcript), b_confirmation_hash: await ref.codeHash(comparison), approval_hash: await ref.codeHash(approval), plan_id: plan.body.plan_id, plan_binding_hash: await ref.codeHash(plan), predecessor_epoch: 1, predecessor_hash: await ref.codeHash(f.list), device_id: b.device.id, epoch: 2, list_hash: await ref.codeHash(list), state: "committed" }, f.self.signing);
      // Even give the network a valid B signature. Network-restored consent
      // cannot stand in for this endpoint's absent durable positive comparison.
      await ref.verifyApproval(approval, comparison, offer, transcript, Date.now());
      await ref.verifyCodeMessage("plan-binding", plan, connector.sign_key);
      const forged = { offer, transcript, comparison, approval, plan, receipt, list };
      await client.trustedAddCode!.pair(offered.pair_id, bootstrapEnvelope(f.binding, { kind: v.extension, revision: 6, operation: "terminal_result", body: forged }, f.self, b.device));
      let candidate: any;
      for (let i = 0; i < 16; i++) {
        const delivered = await bootstrap.next(); expect(delivered.type).toBe("add_code_notice");
        const payload = await p.openEnvelope(delivered.envelope, b.device.id, b.encryption, provisional);
        if (payload.operation !== "status_changed") { expect(payload.operation).toBe("terminal_result"); candidate = payload.body; break; }
        expect(payload.body).toEqual({ pair_id: offered.pair_id, offer_hash: await ref.codeHash(offer) });
      }
      expect(candidate).toBeDefined();
      expect(await joining.accept(candidate.offer, candidate.transcript, candidate.comparison, candidate.approval, candidate.plan, candidate.receipt, candidate.list, f.list)).toBe(false);
      expect(joining.installed).toBeNull(); expect(joining.contentKeys).toEqual([]);
      expect(pairing.code.status(a.device.id, statusBody).approval).toBeNull();
      expect(f.store.list(f.binding).body.devices.some(d => d.id === b.device.id)).toBe(false);
      return;
    }
    if (scenario === "sas mismatch") {
      joining.rejected = true;
      await sendPair("abort", await ref.signCodeMessage("abort", { ...v, pair_id: offered.pair_id, offer_hash: await ref.codeHash(offer), transcript_hash: await ref.codeHash(transcript), reason: "sas_mismatch" }, b.signing));
      expect((await request("trusted_add_status", statusBody)).body.terminal.body.reason).toBe("sas_mismatch");
      expect(joining.installed).toBeNull(); expect(logs).toContain("trusted_add_code_terminal_cancelled"); return;
    }
    const comparison = await ref.signCodeMessage("joiner-comparison", { ...await ref.comparisonContext(offer, transcript), sas_commitment: offer.body.sas_commitment, confirmation_action_id: id() }, b.signing);
    const approval = await ref.signCodeMessage("approve", { ...await ref.comparisonContext(offer, transcript), b_confirmation_hash: await ref.codeHash(comparison), approval_action_id: id(), issued: Date.now() }, a.owner);
    expect((await request("trusted_add_approve", { clientActionId: approval.body.approval_action_id, approval })).body.code).toBe("comparison_required");
    joining.confirmed = await ref.codeHash(transcript);
    await sendPair("comparison", comparison);
    expect((await request("trusted_add_approve", { clientActionId: approval.body.approval_action_id, approval })).body.state).toBe("approved");
    const plan = (await request("membership_prepare", { clientActionId: id(), expectedEpoch: 1, remove: [], pair_id: offered.pair_id })).body;
    // The separate notice must not add packets to the frozen Pair route.
    const notice = notices.shift(); expect(notice.type).toBe("add_code_notice");
    const aSeed = random(32), proposal = { plan_id: plan.plan_id, binding: f.binding, next_epoch: 2, previous: await ref.codeHash(f.list), endpoint_id: a.device.id, key_id: id(), enc_key: hex(await c.publicKey("X25519", aSeed)) };
    const ready = (await request("key_proposal", { plan_id: plan.plan_id, proposal: { body: proposal, signature: hex(await c.sign(a.signing, cat(domain("key-proposal"), C(proposal)))) } })).body;
    const connectorProposal = ready.proposals.find((q: any) => q.body.endpoint_id === connector.id).body;
    const next = await p.signList({ ...f.list.body, epoch: 2, previous: proposal.previous, connector: { ...connector, key_id: connectorProposal.key_id, enc_key: connectorProposal.enc_key }, devices: [{ ...a.device, key_id: proposal.key_id, enc_key: proposal.enc_key }, b.device].sort((a: any,b: any) => a.id.localeCompare(b.id)) }, "owner", a.owner);
    const cancel = { pair_id: offered.pair_id, clientActionId: offerRequest.clientActionId, reason: "user_cancelled" };
    if (scenario === "expiry") {
      const clock = spyOn(Date, "now").mockReturnValue(ticket.expires);
      try {
        pairing.code.sweep();
        expect((await post("fetch", { locator: parsed.locator })).status).toBe(404);
        expect(pairing.code.status(a.device.id, statusBody).state).toBe("expired");
      } finally { clock.mockRestore(); }
      expect(f.store.get(f.binding, "staged_key", plan.plan_id)).toBeNull();
      expect(f.store.get(f.binding, "membership_active", plan.previous)).toBeNull();
      expect(f.store.list(f.binding).body.epoch).toBe(1); expect(joining.installed).toBeNull();
      expect(logs).toContain("trusted_add_code_terminal_expired");
    } else if (scenario === "cancel wins") {
      const cancelled = await a.send("trusted_add_cancel", cancel);
      const committed = await a.send("membership_commit", { plan_id: plan.plan_id, list: next });
      await transport.poll(a.device.id, "connected_connector"); await transport.flush(); await a.fetch();
      expect(a.messages.find(m => m.request_id === cancelled.request_id).body.state).toBe("cancelled");
      expect(a.messages.find(m => m.request_id === committed.request_id).operation).toBe("error");
      expect(f.store.list(f.binding).body.epoch).toBe(1); expect(joining.installed).toBeNull();
    } else {
      const interrupted = scenario === "commit notice unknown" ? spyOn(client.trustedAddCode!, "pair").mockRejectedValueOnce(Error("mailbox_timeout_unknown")) : undefined;
      await a.send("membership_commit", { plan_id: plan.plan_id, list: next }); await transport.poll(a.device.id, "connected_connector");
      interrupted?.mockRestore();
      expect(f.store.list(f.binding)).toEqual(next);
      expect(logs).toContain("trusted_add_code_terminal_delivery_started");
      expect(logs).toContain(scenario === "commit notice unknown" ? "trusted_add_code_terminal_delivery_unknown" : "trusted_add_code_terminal_delivery_ok");
      // B receives the durable signed winner before registration invalidates
      // the predecessor socket, independently of any status-read round trip.
      if (scenario !== "commit notice unknown") {
        let direct: any;
        for (let i = 0; i < 16; i++) {
          const frame = await bootstrap.next();
          const payload = await p.openEnvelope(frame.envelope, b.device.id, b.encryption, provisional);
          if (payload.operation === "terminal_result") { direct = payload.body; break; }
        }
        expect(direct.list).toEqual(next);
        await ref.verifyCodeMessage("commit-receipt", direct.receipt, connector.sign_key);
      } else {
        expect(f.store.entries(f.binding, "code_notifications").length).toBeGreaterThan(0);
      }
      if (scenario === "commit wins") expect(pairing.code.cancel(a.device.id, cancel).state).toBe("committed");
      // Match HostedE2ERuntime activation: publish the signed head, reconnect
      // with the rotated connector key, and reinstall the independent adapter.
      await client.send({ type: "register", list: next }); await client.receive();
      await transport.close();
      client = await WssMailboxClient.connect(host.url, f.binding, f.self, undefined, host.cert);
      expect(await client.negotiateTrustedAddCode(code => logs.push(code))).toBe(true);
      transport = new E2EAppTransport(f.store, f.binding, f.self, client, code => logs.push(code), { ...transport.services, trustedAddCode: client.trustedAddCode! });
      transport.attach(f.app); await transport.initializeTrustedAddCode();
      expect(host.box.currentList()).toEqual(next);
    }
    const statusRequest = await ref.signCodeMessage("join-status", { ...v, binding: f.binding, pair_id: offered.pair_id, offer_hash: await ref.codeHash(offer), transcript_hash: await ref.codeHash(transcript), device_id: b.device.id, request_id: id() }, b.signing);
    expect((await post(`status?binding=${f.binding}`, { type: "add_code_join_status", request: statusRequest })).body.type).toBe("add_code_read_pending");
    await client.trustedAddCode!.synchronize(true);
    const statusResult = (await post(`status?binding=${f.binding}`, { type: "add_code_join_status", request: statusRequest })).body;
    const statusFrame = { type: "add_code_join_status", request: statusRequest };
    const joined = p.unpad(await c.hpkeOpen(b.encryption, unhex(statusResult.enc), cat(ref.E("status-response"), unhex(await ref.codeHash(statusFrame))), C(statusFrame), unhex(statusResult.ciphertext)));
    expect(await c.verify(unhex(connector.sign_key), cat(ref.E("status-result"), C(joined.body)), unhex(joined.signature))).toBe(true);
    expect(joined.body.state).toBe(scenario === "cancel wins" ? "cancelled" : scenario === "expiry" ? "expired" : "committed");
    if (scenario !== "cancel wins" && scenario !== "expiry") expect(await joining.accept(offer, transcript, comparison, approval, joined.body.plan_binding, joined.body.receipt, joined.body.list, f.list)).toBe(true);
    const evidenceRequest = await ref.signCodeMessage("survivor-evidence-request", { ...v, binding: f.binding, pair_id: offered.pair_id, offer_hash: await ref.codeHash(offer), plan_id: plan.plan_id, plan_binding_hash: await ref.codeHash(plan.plan_binding), predecessor_epoch: 1, predecessor_hash: await ref.codeHash(f.list), device_id: a.device.id, request_id: id(), recipient: "proposal" }, a.signing);
    const evidenceFrame = { type: "add_terminal_fetch", request: evidenceRequest };
    expect((await post(`terminal?binding=${f.binding}`, evidenceFrame)).body.type).toBe("add_code_read_pending");
    await client.trustedAddCode!.synchronize(true);
    const evidence = (await post(`terminal?binding=${f.binding}`, evidenceFrame)).body, ectx = await ref.survivorHpkeContext(evidenceRequest);
    const terminal = p.unpad(await c.hpkeOpen(aSeed, unhex(evidence.enc), ectx.info, ectx.aad, unhex(evidence.ciphertext)));
    await ref.verifyCodeMessage("survivor-evidence-result", terminal, connector.sign_key);
    expect(terminal.body.result).toBe(scenario === "cancel wins" || scenario === "expiry" ? "noncommitted" : "committed");
    if (scenario === "commit" || scenario === "commit wins") {
      added = await new AppDevice(host.url, host.cert, f.binding).init();
      added.device = b.device; added.signing.set(b.signing); added.encryption.set(b.encryption); added.list = next;
      await added.connect(); transport.reconcileScopes(); await transport.flush(); await added.fetch();
      expect(added.scope).toBeDefined();
      if (scenario === "commit") {
        async function reconnectOwner(list: any, seed: Uint8Array) {
          a.close(); a.list = list; a.device = list.body.devices.find((d: any) => d.id === a.device.id);
          a.encryption.set(seed); a.sequence = 0; a.through = 0; a.messages.length = 0;
          await a.connect();
          nextFrame = a.socket.next.bind(a.socket);
          a.socket.next = async () => { for (;;) { const frame = await nextFrame(); if (frame.type === "pair") pairs.push(frame); else if (frame.type === "add_code_notice") notices.push(frame); else return frame; } };
          transport!.reconcileScopes(); await transport!.flush(); await a.fetch();
        }
        await reconnectOwner(next, aSeed);
        expect((await request("protocol", { maxVersion: 3, accept: [TRUSTED_ADD_CODE_CAPABILITY] })).body.capabilities).toContain(TRUSTED_ADD_CODE_CAPABILITY);
        const revoke = (await request("membership_prepare", { clientActionId: id(), expectedEpoch: 2, remove: [b.device.id], pair_id: null })).body;
        const seed = random(32), q = { plan_id: revoke.plan_id, binding: f.binding, next_epoch: 3, previous: await ref.codeHash(next), endpoint_id: a.device.id, key_id: id(), enc_key: hex(await c.publicKey("X25519", seed)) };
        const staged = (await request("key_proposal", { plan_id: revoke.plan_id, proposal: { body: q, signature: hex(await c.sign(a.signing, cat(domain("key-proposal"), C(q)))) } })).body;
        const cp = staged.proposals.find((p: any) => p.body.endpoint_id === connector.id).body;
        const revoked = await p.signList({ ...next.body, epoch: 3, previous: q.previous, connector: { ...next.body.connector, key_id: cp.key_id, enc_key: cp.enc_key }, devices: [{ ...a.device, key_id: q.key_id, enc_key: q.enc_key }] }, "owner", a.owner);
        await a.send("membership_commit", { plan_id: revoke.plan_id, list: revoked }); await transport.poll(a.device.id, "connected_connector");
        await client.send({ type: "register", list: revoked }); await client.receive(); await transport.close();
        client = await WssMailboxClient.connect(host.url, f.binding, f.self, undefined, host.cert);
        expect(await client.negotiateTrustedAddCode(code => logs.push(code))).toBe(true);
        transport = new E2EAppTransport(f.store, f.binding, f.self, client, code => logs.push(code), { ...transport.services, trustedAddCode: client.trustedAddCode! });
        transport.attach(f.app); await transport.initializeTrustedAddCode();
        await reconnectOwner(revoked, seed);
        expect((await request("protocol", { maxVersion: 3, accept: [TRUSTED_ADD_CODE_CAPABILITY] })).body.capabilities).toContain(TRUSTED_ADD_CODE_CAPABILITY);
        const fresh = await ref.parseCode(await ref.generateCode());
        const retry = { ...offerRequest, locator: fresh.locator, record_id: id(), record_salt: id(), clientActionId: id(), epoch: 3, list_hash: await ref.codeHash(revoked) };
        const signed = await ref.signCodeMessage("offer-request", retry, a.owner);
        await request("trusted_add_offer", { request: retry, owner_signature: signed.signature });
        expect(pairs.shift().type).toBe("pair");
      }
    }
    const capture = JSON.stringify(host.frames), logText = logs.join();
    for (const needle of [typed, ticket.ticket_key, offer.body.invitation.body.qr.secret, values.sas, hex(b.encryption)]) {
      expect(capture).not.toContain(needle); expect(logText).not.toContain(needle);
    }
  } finally { bootstrap?.close(); added?.close(); a.close(); await transport?.close(); await client?.close(); await host.close(); await f.close(); }
}, 60000);
