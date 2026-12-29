// SPDX-License-Identifier: MIT
import { expect, spyOn, test } from "bun:test";
import { createConnection } from "node:net";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { runCli } from "../../src/cli/main";
import { DeliveryStore } from "../../src/core/store";
import { Application } from "../../src/core/application";
import { MediaService } from "../../src/core/media";
import { ExtensionQuotaRefusal } from "../../src/e2e/extension-rpc-fence";
import { HostedE2ERuntime } from "../../src/e2e/hosted-runtime";
import { E2EAppTransport } from "../../src/e2e/transport";
import { ControlPairingProvider } from "../../src/e2e/cli-provider";
import { WssMailboxClient } from "../../src/e2e/mailbox";
import { createIdentity } from "../../src/e2e/pairing";
import { C, cat, hex, publicKey, random, sha, sign, unhex } from "../../src/e2e/crypto";
import { bootstrapEnvelope, domain, openBootstrap, pairing, signList } from "../../src/e2e/wire";
import { verifyInvitation, verifyTrustedChain } from "../../src/e2e/trusted-add";
import { AppDevice, AppSocket } from "../support/app-device";
import { hostedMailbox } from "../support/hosted-mailbox";

async function control(dir: string, body: unknown): Promise<any> {
  return new Promise((resolve, reject) => {
    const socket = createConnection(join(dir, "pairing.sock")); let data = "";
    socket.on("error", reject); socket.on("connect", () => socket.write(Buffer.concat([C(body), Buffer.from("\n")])));
    socket.on("data", part => { data += part; });
    socket.on("end", () => { try { resolve(JSON.parse(data)); } catch (error) { reject(error); } });
  });
}

const originalConnect = WssMailboxClient.connect.bind(WssMailboxClient);

test.each(["privacy", "alarm", "lost result", "console refusal", "scope priority", "quota initialization"])("hosted trusted add: %s", async scenario => {
  const host = hostedMailbox(true), scratch = join(import.meta.dir, ".scratch"); mkdirSync(scratch, { recursive: true });
  const dir = mkdtempSync(join(scratch, "hosted-trusted-")), core = new DeliveryStore(dir);
  const vector = await Bun.file(new URL("../../../protocol/vectors/boot-pairing-v1.json", import.meta.url)).json();
  const issued = Date.now(), setup = { ...vector.commit.transcript.setup, url: host.url, issued, expires: issued + 600000 };
  const path = join(dir, "boot.json");
  writeFileSync(path, JSON.stringify({ setup, candidate_token: "33".repeat(32), secret: vector.secret,
    setup_signature: hex(sign(unhex(vector.fixture_seeds.device), cat(domain("boot-setup"), C(setup)))) }), { mode: 0o600 });
  const config = { dataDir: dir, bootPairFile: path, listen: { host: "127.0.0.1", port: 0 }, e2e: { hosted: { url: host.url, binding: setup.binding, profile: "main" } } };
  const connect = spyOn(WssMailboxClient, "connect");
  let runtime: HostedE2ERuntime | undefined, bootstrap: AppSocket | undefined, addedPhone: AppDevice | undefined;
  const admin = await new AppDevice(host.url, host.cert, setup.binding).init();
  try {
    runtime = await HostedE2ERuntime.start(config, core);
    const r = runtime as any, binding = setup.binding;
    clearInterval(r.timer); r.schedule = () => {}; r.enroll = async () => true; r.session.state = () => ({});
    const list = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: hex(publicKey("Ed25519", admin.owner)), connector: r.self.device, devices: [admin.device] }, "owner", admin.owner);
    admin.list = list; r.store.install(list, list.body.owner_key);
    host.box.provision({ binding, connector: r.self.device, expires: issued + 600000 });
    connect.mockImplementation(async (url, binding, self, signal) => originalConnect(url, binding, self, signal, host.cert, "hosted"));
    r.port = new Application(core, runtime, new MediaService(core), () => {});
    if (scenario === "quota initialization") {
      const initialize = spyOn(E2EAppTransport.prototype, "initializeTrustedAddCode").mockRejectedValueOnce(new ExtensionQuotaRefusal());
      try {
        await expect(r.activate()).rejects.toThrow("quota_exceeded");
        const retained = r.transport.mailbox;
        expect(r.codeInitializationPending).toBe(true);
        await r.pump();
        expect(r.transport.mailbox).toBe(retained);
        expect(r.codeInitializationPending).toBe(false);
        expect(initialize).toHaveBeenCalledTimes(2);
        expect(host.frames.filter(f => f.input.type === "auth")).toHaveLength(2);
      } finally { initialize.mockRestore(); }
      return;
    }
    if (scenario === "scope priority") {
      const initialize = E2EAppTransport.prototype.initializeTrustedAddCode;
      const priority = spyOn(E2EAppTransport.prototype, "initializeTrustedAddCode")
        .mockImplementation(async function (this: E2EAppTransport) {
          // The sealed startup scope must be routable before independent
          // add-code route/replay RPCs can hold a slow connection.
          expect(host.frames.some(f => f.endpoint === list.body.connector.id &&
            f.input.type === "publish" && f.input.envelope.header.epoch === 1)).toBe(true);
          await initialize.call(this);
        });
      try { await r.activate(); } finally { priority.mockRestore(); }
    } else await r.activate();
    await r.pump(); await admin.connect(); await admin.fetch();
    expect(admin.scope).toBeDefined();
    if (scenario === "scope priority") return;
    if (scenario === "console refusal") {
      const reply = await control(dir, { operation: "start" });
      expect(reply.ok).toBe(false);
      expect(reply.code).toBe("hosted_console_pair_unsupported");
      await expect(new ControlPairingProvider().payload(dir)).rejects.toThrow("hosted_console_pair_unsupported");
      const output: string[] = [], errors: string[] = [];
      const exit = await runCli(["pair", "--data-dir", dir], {
        home: dir, stdout: line => output.push(line), stderr: line => errors.push(line),
        renderQr: () => { throw Error("unsupported_pair_must_not_render_qr"); },
      });
      expect(exit).toBe(1); expect(output).toHaveLength(0);
      expect(errors.some(line => line.includes("hosted_console_pair_unsupported"))).toBe(true);
      expect(r.store.entries(binding, "pair")).toHaveLength(0);
      expect(core.logs(200).join()).toContain("hosted_console_pair_unsupported");
      return;
    }
    const started = performance.now(), action = { clientActionId: hex(random(16)), admin: false };
    await admin.send("pair_offer", action); await r.pump();
    const offered = await admin.socket.next();
    expect(offered.type).toBe("pair"); expect(performance.now() - started).toBeLessThan(15000);
    await admin.send("pair_offer", action); await r.pump();
    expect(await admin.socket.next()).toEqual(offered);
    expect(r.store.entries(binding, "pair")).toHaveLength(1);
    const adminIdentity = { device: admin.device, signing: admin.signing, encryption: admin.encryption };
    const invitation = openBootstrap(offered.envelope, binding, adminIdentity, list.body.connector).body;
    verifyInvitation(invitation, Date.now());
    const qr = invitation.body.qr, joining = createIdentity();
    bootstrap = new AppSocket(host.url, host.cert, { binding, endpoint: joining.device.id, pair_id: qr.pair_id });
    await bootstrap.opened();
    async function send(kind: string, operation: string, body: unknown) {
      bootstrap!.send({ type: "pair", pair_id: qr.pair_id, envelope: bootstrapEnvelope(binding, { kind, operation, body }, joining, list.body.connector) });
      for (let i = 0; r.store.entries(binding, "hosted_pair_inbox").length === 0 && i < 100; i++) await Bun.sleep(5);
      expect(r.store.entries(binding, "hosted_pair_inbox").length).toBe(1);
      await r.pump();
    }
    await send("trusted_add_v1", "chain_request", { device: joining.device, invitation_hash: hex(sha(C(invitation))), after_epoch: 0 });
    if (scenario === "privacy") {
      expect(host.frames.some(f => f.input.type === "pair" && f.endpoint === joining.device.id)).toBe(true);
      expect(host.frames.some(f => f.input.type === "pair" && f.endpoint === list.body.connector.id)).toBe(true);
    }
    const page = openBootstrap((await bootstrap.next()).envelope, binding, joining, list.body.connector).body;
    verifyTrustedChain(invitation, page.lists);
    await r.activate();
    await r.pump();
    const replayed = openBootstrap((await bootstrap.next()).envelope, binding, joining, list.body.connector).body;
    expect(replayed).toEqual(page);
    await send("pair", "hello", { device: joining.device, device_nonce: hex(random(32)), owner_key: list.body.owner_key });
    const challenge = openBootstrap((await bootstrap.next()).envelope, binding, joining, list.body.connector).body;
    const proof = pairing(challenge.transcript, unhex(qr.secret), Date.now());
    await send("pair", "proof", { transcript: challenge.transcript, device_proof: proof.device_proof, connector_proof: challenge.connector_proof, connector_signature: challenge.connector_signature, device_signature: hex(sign(joining.signing, cat(domain("pair-transcript"), C(challenge.transcript)))) });
    await send("pair", "confirm", { pair_id: qr.pair_id, transcript_hash: proof.hash, confirmed: true });
    if (scenario === "alarm") {
      const clock = spyOn(Date, "now").mockReturnValue(issued + 61000);
      try { await host.alarm(); } finally { clock.mockRestore(); }
      await Bun.sleep(10); expect(bootstrap.ws.readyState).toBe(WebSocket.OPEN);
    }
    const status = await control(dir, { operation: "status", pair_id: qr.pair_id });
    expect(status.result.sas).toBe(proof.sas);
    expect((await control(dir, { operation: "confirm", pair_id: qr.pair_id, confirmed: true })).ok).toBe(true);
    async function request(operation: string, body: unknown) {
      const sent = await admin.send(operation, body); await r.pump(); await r.pump(); await admin.fetch();
      const reply = admin.messages.find(m => m.request_id === sent.request_id); expect(reply).toBeDefined(); expect(reply.operation).not.toBe("error"); return reply.body;
    }
    const plan = await request("membership_prepare", { clientActionId: hex(random(16)), expectedEpoch: 1, remove: [], pair_id: qr.pair_id });
    const encryption = random(32), proposal = { plan_id: plan.plan_id, binding, next_epoch: 2, previous: plan.previous, endpoint_id: admin.device.id, key_id: hex(random(16)), enc_key: hex(publicKey("X25519", encryption)) };
    const ready = await request("key_proposal", { plan_id: plan.plan_id, proposal: { body: proposal, signature: hex(sign(admin.signing, cat(domain("key-proposal"), C(proposal)))) } });
    const connector = ready.proposals.find((p: any) => p.body.endpoint_id === list.body.connector.id).body;
    const survivor = { ...admin.device, key_id: proposal.key_id, enc_key: proposal.enc_key };
    const next = signList({ ...list.body, epoch: 2, previous: plan.previous, connector: { ...list.body.connector, key_id: connector.key_id, enc_key: connector.enc_key }, devices: [survivor, joining.device].sort((a, b) => a.id < b.id ? -1 : 1) }, "owner", admin.owner);
    let dropped: any;
    if (scenario === "lost result") host.pairFault((endpoint, input) => {
      if (endpoint !== list.body.connector.id || input.envelope.header.recipients[0].id !== joining.device.id) return false;
      dropped = input; host.pairFault(); return true;
    });
    await admin.send("membership_commit", { plan_id: plan.plan_id, list: next });
    await r.pump();
    if (scenario !== "lost result") await r.pump();
    if (scenario === "lost result") {
      for (let i = 0; !dropped && i < 100; i++) await Bun.sleep(5);
      expect(!!dropped).toBe(true);
      expect(host.storage.get(`pair:${qr.pair_id}`).packets.some((p: any) => p.envelope.header.id === dropped.envelope.header.id)).toBe(false);
      expect(r.store.get(binding, "pair_result", qr.pair_id)?.header.id === dropped.envelope.header.id).toBe(true);
      // Lose the queued bytes before relay storage, then reconnect the socket.
      await r.transport.mailbox.close();
      await r.activate();
    }
    const delivered = await bootstrap.next();
    if (scenario === "lost result") {
      expect(delivered).toEqual(dropped);
      expect(host.frames.filter(f => f.input.type === "pair" && f.input.envelope.header.id === dropped.envelope.header.id && f.output)).toHaveLength(1);
      expect(host.storage.get(`pair:${qr.pair_id}`).packets.filter((p: any) => p.envelope.header.id === dropped.envelope.header.id)).toHaveLength(1);
    }
    expect(openBootstrap(delivered.envelope, binding, joining, list.body.connector).body).toEqual(next);
    expect(host.box.currentList()).toEqual(next);
    await r.pump();
    addedPhone = await new AppDevice(host.url, host.cert, binding).init();
    addedPhone.device = joining.device; addedPhone.signing.set(joining.signing); addedPhone.encryption.set(joining.encryption); addedPhone.list = next;
    await addedPhone.connect(); await addedPhone.fetch();
    expect(addedPhone.scope).toBeDefined();
    if (scenario === "lost result") {
      expect(r.store.get(binding, "pair_result", qr.pair_id)?.header.id === dropped.envelope.header.id).toBe(true);
      const clock = spyOn(Date, "now").mockReturnValue(qr.expires);
      try { r.expirePairResults(); expect(r.store.entries(binding, "pair_result")).toHaveLength(0); }
      finally { clock.mockRestore(); }
    }
    const logs = core.logs(200).join();
    if (scenario === "lost result") {
      expect(logs).toContain("trusted_add_result_republished");
      expect(logs).toContain("trusted_add_result_expired");
    }
    expect(logs).toContain("trusted_add_offer_sent"); expect(logs).toContain("trusted_add_bootstrap_ok");
    expect(logs).not.toContain(qr.secret); expect(JSON.stringify(host.frames)).not.toContain(qr.secret);
  } finally { bootstrap?.close(); addedPhone?.close(); admin.close(); connect.mockRestore(); await runtime?.close(); await host.close(); core.close(); rmSync(dir, { recursive: true, force: true }); }
}, 30000);
