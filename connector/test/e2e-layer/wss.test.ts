// SPDX-License-Identifier: MIT
import { test, expect } from "bun:test";
import { Database } from "bun:sqlite";
import { LocalMailbox, WssMailboxClient } from "../../src/e2e/mailbox";
import { startLocalMailbox } from "../../src/e2e/local-server";
import { createIdentity, PairingSessions } from "../../src/e2e/pairing";
import { E2EStore } from "../../src/e2e/store";
import { signList, openEnvelope, bootstrapEnvelope, openBootstrap } from "../../src/e2e/wire";
import { EncryptedMedia } from "../../src/e2e/media";
import { C, cat, hex, publicKey, random, sha, sign } from "../../src/e2e/crypto";
import { domain } from "../../src/e2e/wire";
import { mkdirSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { join } from "node:path";
function testTls() {
  const scratch=join(import.meta.dir,".scratch");mkdirSync(scratch,{recursive:true,mode:0o700});const dir=mkdtempSync(join(scratch,"tls-"));
  const keyPath=join(dir,"key.pem"),certPath=join(dir,"cert.pem");
  const generated=Bun.spawnSync(["openssl","req","-new","-x509","-newkey","rsa:2048","-nodes","-config","/dev/null","-keyout",keyPath,"-out",certPath,"-days","1","-subj","/CN=127.0.0.1","-addext","subjectAltName=IP:127.0.0.1"],{stdout:"ignore",stderr:"pipe"});
  if(generated.exitCode!==0){rmSync(dir,{recursive:true,force:true});throw Error("local_test_tls_generation_failed");}
  return {cert:readFileSync(certPath,"utf8"),key:readFileSync(keyPath,"utf8"),close:()=>rmSync(dir,{recursive:true,force:true})};
}
test("real loopback TLS/WSS: connector auth, device auth, ciphertext delivery and signed HTTPS chunks", async () => {
  const tls=testTls(),{key,cert}=tls;
  const db = new Database(":memory:"), endpointDb = new Database(":memory:"), store = new E2EStore(endpointDb, random(32)), connector = createIdentity(), device = createIdentity(true), binding = "gw-tls", owner = random(32);
  let peer = connector.device;
  const options = { mailbox: new LocalMailbox(db), port: 0, tls: { key, cert }, route: () => ({ binding, endpoint: peer.id }) };
  const server = startLocalMailbox(options);
  options.mailbox = new LocalMailbox(db, `https://127.0.0.1:${server.port}`);
  const url = `wss://127.0.0.1:${server.port}/e2e/v1`, clients: WssMailboxClient[] = [];
  try {
    const list = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: hex(publicKey("Ed25519", owner)), connector: connector.device, devices: [device.device] }, "owner", owner);
    store.install(list, list.body.owner_key);
    options.mailbox.provision({ binding, connector: connector.device, expires: Date.now() + 600000 });
    const probe = await fetch(url.replace(/^wss:/, "https:"), { tls: { ca: cert } });
    expect(probe.status).toBe(426);
    const initial = await WssMailboxClient.connect(url, binding, connector, undefined, cert);
    clients.push(initial);
    await initial.send({ type: "register", list });
    expect((await initial.receive()).type).toBe("list_batch");
    await initial.close();
    const sender = await WssMailboxClient.connect(url, binding, connector, undefined, cert);
    clients.push(sender);
    sender.pinEpoch(1);
    peer = device.device;
    const recipient = await WssMailboxClient.connect(url, binding, device, undefined, cert);
    clients.push(recipient);
    recipient.pinEpoch(1);
    const qr = new PairingSessions(store, binding, connector).offer(url);
    const offer = { type: "pair" as const, pair_id: qr.pair_id, envelope: bootstrapEnvelope(binding, { kind: "pair", operation: "offer", body: qr }, connector, device.device) };
    options.mailbox.deliverPairOffer(offer);
    // Pair frames bypass the ordinary receipt queue; they reach subscribePairs.
    const received = await new Promise<{ type: string; envelope: any }>((resolve) => recipient.subscribePairs(resolve));
    expect(received.type).toBe("pair");
    expect(openBootstrap(received.envelope, binding, device, connector.device).body).toEqual(qr);
    const payload = { kind: "app_v3", operation: "live", request_id: hex(random(16)), scope: null, body: { canary: "loopback-private-canary" }, preview: null }, envelope = store.enqueue(binding, connector, payload);
    await sender.send({ type: "publish", envelope });
    expect((await sender.receive()).hash).toBe(hex(sha(C(envelope))));
    await recipient.send({ type: "fetch", epoch: 1, sender: connector.device.id, after: 0, limit: 100 });
    const batch = await recipient.receive();
    expect(openEnvelope(batch.envelopes[0], device.device.id, device.encryption, list)).toEqual(payload);
    // Trust only this run's temporary loopback certificate, with no global TLS bypass.
    const media = new EncryptedMedia(store, binding), prepared = media.prepare(new TextEncoder().encode("loopback-private-canary"), "private.txt", "text/plain"), chunk = prepared.chunks[0]!;
    await sender.send({ type: "blob_reserve", file_id: prepared.manifest.file_id, chunks: 1, recipients: [device.device.id] });
    // A fetch receipt fences the preceding reservation on this WSS connection.
    await sender.send({ type: "fetch", epoch: 1, sender: device.device.id, after: 0, limit: 1 });
    await sender.receive();
    await sender.blob("PUT", prepared.manifest.file_id, 0, chunk);
    expect(await recipient.blob("GET", prepared.manifest.file_id, 0)).toEqual(chunk);
  }
  finally {
    for (const client of clients)
      await client.close();
    await server.stop(true);
    store.destroy();
    endpointDb.close();
    db.close();
    tls.close();
  }
}, 15000);

test("WSS keeps safe mailbox errors, allows retries and hides internal errors", async () => {
  const tls = testTls(), db = new Database(":memory:"), endpointDb = new Database(":memory:");
  const store = new E2EStore(endpointDb, random(32)), connector = createIdentity(), device = createIdentity(), owner = random(32), binding = "gw-errors";
  const options = { mailbox: new LocalMailbox(db), port: 0, tls, route: () => ({ binding, endpoint: connector.device.id }) };
  const server = startLocalMailbox(options), url = `wss://127.0.0.1:${server.port}/e2e/v1`;
  options.mailbox = new LocalMailbox(db, `https://127.0.0.1:${server.port}`);
  const clients: WssMailboxClient[] = [];
  try {
    const list = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: hex(publicKey("Ed25519", owner)), connector: connector.device, devices: [device.device] }, "owner", owner);
    store.install(list, list.body.owner_key);
    options.mailbox.provision({ binding, connector: connector.device, expires: Date.now() + 600000 });
    const boot = await WssMailboxClient.connect(url, binding, connector, undefined, tls.cert);
    clients.push(boot);
    await boot.send({ type: "register", list }); await boot.receive(); await boot.close();
    const sender = await WssMailboxClient.connect(url, binding, connector, undefined, tls.cert);
    clients.push(sender);
    const envelope = store.enqueue(binding, connector, { kind: "app_v3", operation: "live" });
    await sender.send({ type: "publish", envelope }); const receipt = await sender.receive();
    const unsigned = { header: envelope.header, wraps: envelope.wraps, ciphertext: "ff".repeat(envelope.header.bucket + 16) };
    const changed = { ...unsigned, signature: hex(sign(connector.signing, cat(domain("envelope"), C(unsigned)))) };
    await sender.send({ type: "publish", envelope: changed });
    expect(await sender.receive()).toEqual({ type: "error", code: "idempotency_conflict" });
    await sender.send({ type: "publish", envelope });
    expect(await sender.receive()).toEqual(receipt);
    await sender.send({ type: "fetch", epoch: 1, sender: device.device.id, after: 0, limit: 101 });
    expect(await sender.receive()).toEqual({ type: "error", code: "invalid_shape" });
    // A real SQLite error must not expose its SQL or file details on the wire.
    db.exec("DROP TABLE mb_erased");
    await sender.send({ type: "fetch", epoch: 1, sender: device.device.id, after: 0, limit: 1 });
    expect(await sender.receive()).toEqual({ type: "error", code: "invalid_envelope" });
  } finally {
    for (const client of clients) await client.close();
    await server.stop(true); store.destroy(); endpointDb.close(); db.close(); tls.close();
  }
}, 15000);
