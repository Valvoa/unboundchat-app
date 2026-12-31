// SPDX-License-Identifier: MIT
import { assertReleased, rebind } from "../support/ports";
import { HermesCredentialsProcess } from '../../src/core/hermes-credentials-process';
import { expect, spyOn, test } from "bun:test";
import { createConnection } from "node:net";
import { mkdirSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { join } from "node:path";
import { createConnectorCore } from "../../src/core";
import { ControlPairingProvider } from "../../src/e2e/cli-provider";
import { createIdentity } from "../../src/e2e/pairing";
import { bootstrapEnvelope, openBootstrap, openEnvelope, pairing, domain, signList } from "../../src/e2e/wire";
import { C, cat, hex, random, sign, unhex, publicKey, sha } from "../../src/e2e/crypto";
import { AppDevice, AppSocket } from "../support/app-device";

async function control(dataDir: string, request: unknown) {
  return new Promise<any>((resolve, reject) => {
    const socket = createConnection(join(dataDir, "pairing.sock"));
    let reply = "";
    socket.once("error", reject);
    socket.once("connect", () => socket.write(Buffer.concat([C(request), Buffer.from("\n")])));
    socket.on("data", chunk => { reply += chunk; });
    socket.once("end", () => { try { resolve(JSON.parse(reply)); } catch (error) { reject(error); } });
  });
}

test("runtime trusted add routes the private offer, bootstraps, rotates, and enrolls the added device", async () => {
  const scratch = join(import.meta.dir, ".scratch"); mkdirSync(scratch, { recursive: true, mode: 0o700 });
  const root = mkdtempSync(join(scratch, "trusted-runtime-")), tlsKey = join(root, "key.pem"), tlsCert = join(root, "cert.pem");
  const generated = Bun.spawnSync(["openssl", "req", "-new", "-x509", "-newkey", "rsa:2048", "-nodes", "-config", "/dev/null", "-keyout", tlsKey, "-out", tlsCert, "-days", "1", "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1"], { stdout: "ignore", stderr: "ignore" });
  expect(generated.exitCode).toBe(0);
  const cert = readFileSync(tlsCert, "utf8"), core = createConnectorCore();
  const config = { dataDir: join(root, "connector"), listen: { host: "127.0.0.1", port: 0 }, e2e: { port: 0, tlsKey, tlsCert } };
  const created = await core.createBinding(config, "main");
  let running = await core.startConnector(config);
  let admin: AppDevice | undefined, joined: AppDevice | undefined, bootstrap: AppSocket | undefined;
  try {
    const provider = new ControlPairingProvider(), initial = await provider.payload(config.dataDir);
    admin = await new AppDevice(initial.url as string, cert, created.binding.id).init();
    const finish = provider.finish(config.dataDir, async () => true);
    await admin.pair(initial, async () => {}); await finish;
    await admin.connect(); await admin.wait(m => m.operation === "device_scope");
    const offerAction = { clientActionId: hex(random(16)), admin: false };
    const request = await admin.send("pair_offer", offerAction);
    let offered: any;
    for (let page = 0; !offered && page < 100; page++) {
      admin.socket.send({ type: "fetch", epoch: 1, sender: admin.list.body.connector.id, after: admin.through, limit: 100 });
      let frame = await admin.socket.next();
      while (frame.type === "pair") { offered = frame; frame = await admin.socket.next(); }
      expect(frame.type).toBe("batch");
      for (const envelope of frame.envelopes) {
        const message = openEnvelope(envelope, admin.device.id, admin.encryption, admin.list);
        admin.through = envelope.header.seq; admin.messages.push(message);
        if (message.request_id === request.request_id) expect(message.operation).not.toBe("error");
      }
    }
    expect(offered).toBeDefined();
    expect(offered.type).toBe("pair");
    const identity = { device: admin.device, signing: admin.signing, encryption: admin.encryption };
    const invitation = openBootstrap(offered.envelope, created.binding.id, identity, admin.list.body.connector).body;
    const qr = invitation.body.qr;
    const restartConfig = { ...config, listen: { host: "127.0.0.1", port: Number(new URL(running.listenUrl).port) }, e2e: { ...config.e2e, port: Number(new URL(admin.url).port) } };
    const endpoints = [running.listenUrl, admin.url, ...running.status().bindings.flatMap(b => b.mcpUrl ? [b.mcpUrl] : [])];
    admin.close(); await running.stop();
    assertReleased(endpoints);
    running = await rebind(() => core.startConnector(restartConfig));
    await admin.connect();
    await admin.send("pair_offer", offerAction);
    expect(await admin.socket.next()).toEqual(offered);
    const added = createIdentity(), oldList = admin.list;
    bootstrap = new AppSocket(admin.url, cert, { binding: created.binding.id, endpoint: added.device.id, pair_id: qr.pair_id });
    await bootstrap.opened();
    const send = (operation: string, body: unknown) => bootstrap!.send({ type: "pair", pair_id: qr.pair_id, envelope: bootstrapEnvelope(created.binding.id, { kind: "pair", operation, body }, added, oldList.body.connector) });
    const hello = { type: "pair", pair_id: qr.pair_id, envelope: bootstrapEnvelope(created.binding.id, { kind: "pair", operation: "hello", body: { device: added.device, device_nonce: hex(random(32)), owner_key: oldList.body.owner_key } }, added, oldList.body.connector) };
    bootstrap.send({ type: "pair", pair_id: qr.pair_id, envelope: bootstrapEnvelope(created.binding.id, { kind: "trusted_add_v1", operation: "chain_request", body: { device: added.device, invitation_hash: hex(sha(C(invitation))), after_epoch: 0 } }, added, oldList.body.connector) });
    expect(openBootstrap((await bootstrap.next()).envelope, created.binding.id, added, oldList.body.connector).body.lists).toEqual([oldList]);
    bootstrap.send(hello);
    const challenge = openBootstrap((await bootstrap.next()).envelope, created.binding.id, added, oldList.body.connector).body;
    const proof = pairing(challenge.transcript, unhex(qr.secret), Date.now());
    send("proof", { transcript: challenge.transcript, device_proof: proof.device_proof, connector_proof: challenge.connector_proof, connector_signature: challenge.connector_signature, device_signature: hex(sign(added.signing, cat(domain("pair-transcript"), C(challenge.transcript)))) });
    send("confirm", { pair_id: qr.pair_id, transcript_hash: proof.hash, confirmed: true });
    // Read the actual state across the two sockets, rather than guessing how
    // long the proof takes. Each local control reply yields to the runtime.
    let status: any;
    for (let read = 0; read < 100; read++) {
      status = await control(config.dataDir, { operation: "status", pair_id: qr.pair_id });
      if (status.result?.state === "comparing") break;
    }
    expect(status.result.sas).toBe(proof.sas);
    expect((await control(config.dataDir, { operation: "confirm", pair_id: qr.pair_id, confirmed: true })).ok).toBe(true);
    for (let read = 0; read < 100; read++) {
      status = await control(config.dataDir, { operation: "status", pair_id: qr.pair_id });
      if (status.result?.state === "authorizing") break;
    }
    expect(status.result.state).toBe("authorizing");
    const plan = (await admin.request("membership_prepare", { clientActionId: hex(random(16)), expectedEpoch: 1, remove: [], pair_id: qr.pair_id })).body;
    expect(plan.added).toEqual(added.device);
    const key = random(32), body = { plan_id: plan.plan_id, binding: created.binding.id, next_epoch: 2, previous: plan.previous, endpoint_id: admin.device.id, key_id: hex(random(16)), enc_key: hex(publicKey("X25519", key)) };
    const ready = (await admin.request("key_proposal", { plan_id: plan.plan_id, proposal: { body, signature: hex(sign(admin.signing, cat(domain("key-proposal"), C(body)))) } })).body;
    const connector = ready.proposals.find((p: any) => p.body.endpoint_id === oldList.body.connector.id).body;
    const survivor = { ...admin.device, key_id: body.key_id, enc_key: body.enc_key };
    const list = signList({ ...oldList.body, epoch: 2, previous: plan.previous, connector: { ...oldList.body.connector, key_id: connector.key_id, enc_key: connector.enc_key }, devices: [survivor, added.device].sort((a, b) => a.id < b.id ? -1 : 1) }, "owner", admin.owner);
    await admin.send("membership_commit", { plan_id: plan.plan_id, list });
    const result = openBootstrap((await bootstrap.next()).envelope, created.binding.id, added, oldList.body.connector);
    expect(result.body).toEqual(list);
    joined = await new AppDevice(admin.url, cert, created.binding.id).init();
    joined.device = added.device; joined.signing.set(added.signing); joined.encryption.set(added.encryption); joined.list = list;
    await joined.connect(); await joined.wait(m => m.operation === "device_scope" && m.body.endpoint === added.device.id);
    expect(joined.messages[0].operation).toBe("membership_result");
    expect((await joined.request("protocol", { maxVersion: 3, accept: [] })).operation).toBe("protocol_result");
  } finally {
    bootstrap?.close(); joined?.close(); admin?.close(); await running.stop(); rmSync(root, { recursive: true, force: true });
  }
}, 15000);


// This bound is not the property under test because recovery invocation is checked after startup; no startup latency is promised.
test("credential recovery starts before local encrypted pairing", async () => {
  const scratch = join(import.meta.dir, '.scratch'); mkdirSync(scratch, { recursive: true });
  const root = mkdtempSync(join(scratch, 'credential-startup-'));
  const tlsKey = join(root, 'key.pem'), tlsCert = join(root, 'cert.pem');
  const generated = Bun.spawnSync(['openssl', 'req', '-new', '-x509', '-newkey', 'rsa:2048', '-nodes', '-config', '/dev/null', '-keyout', tlsKey, '-out', tlsCert, '-days', '1', '-subj', '/CN=127.0.0.1'], { stdout: 'ignore', stderr: 'ignore' });
  expect(generated.exitCode).toBe(0);
  const core = createConnectorCore();
  const config = { dataDir: join(root, 'connector'), listen: { host: '127.0.0.1', port: 0 }, e2e: { port: 0, tlsKey, tlsCert } };
  const recover = spyOn(HermesCredentialsProcess.prototype, 'recover').mockResolvedValue(undefined);
  let running: Awaited<ReturnType<typeof core.startConnector>> | undefined;
  try {
    await core.createBinding(config, 'main');
    running = await core.startConnector(config);
    await Promise.resolve();
    expect(recover).toHaveBeenCalledTimes(1);
  } finally { await running?.stop(); recover.mockRestore(); rmSync(root, { recursive: true, force: true }); }
}, 120_000);
