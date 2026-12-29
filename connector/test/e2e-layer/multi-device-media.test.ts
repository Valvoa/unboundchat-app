// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { Database } from "bun:sqlite";
import { readFileSync } from "node:fs";
import { hex, random } from "../../src/e2e/crypto";
import { createIdentity } from "../../src/e2e/pairing";
import { signList } from "../../src/e2e/wire";
import { E2EStore } from "../../src/e2e/store";
import { EncryptedMedia } from "../../src/e2e/media";
import { E2EAppTransport } from "../../src/e2e/transport";
import { WssMailboxClient } from "../../src/e2e/mailbox";
import { AppDevice } from "../support/app-device";
import { hostedMailbox } from "../support/hosted-mailbox";
import { mediaSeal, mediaOpen } from "../support/protocol";
import { sha, publicKey } from "../support/crypto";

test("the owner's desktop decrypts a phone upload using the connector's encrypted manifest", async () => {
  const host = hostedMailbox(), db = new Database(":memory:"), store = new E2EStore(db, random(32));
  const binding = "gw-multi-device-media", self = createIdentity();
  const phone = await new AppDevice(host.url, host.cert, binding).init();
  const desktop = await new AppDevice(host.url, host.cert, binding).init();
  let transport: E2EAppTransport | undefined;
  try {
    const list = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: hex(await publicKey("Ed25519", phone.owner)), connector: self.device, devices: [phone.device, desktop.device].sort((a, b) => a.id.localeCompare(b.id)) }, "owner", phone.owner);
    store.install(list, list.body.owner_key); phone.list = list; desktop.list = list;
    host.box.provision({ binding, connector: self.device, expires: Date.now() + 600000 });
    const bootstrap = await WssMailboxClient.connect(host.url, binding, self, undefined, host.cert, "hosted");
    await bootstrap.send({ type: "register", list }); expect((await bootstrap.receive()).type).toBe("registered"); await bootstrap.close();
    const client = await WssMailboxClient.connect(host.url, binding, self, undefined, host.cert, "hosted"); client.pinEpoch(1);
    await phone.connect(); await desktop.connect();
    const media = new EncryptedMedia(store, binding), codes: string[] = [];
    transport = new E2EAppTransport(store, binding, self, client, code => codes.push(code), { media });
    const plain = new TextEncoder().encode("phone file for the owner's desktop");
    const manifest = { v: 1 as const, binding, epoch: 1, file_id: hex(random(16)), key: hex(random(32)), nonce_prefix: hex(random(8)), size: plain.length, chunk_size: 65536 as const, chunks: 1, sha256: hex(await sha(plain)), filename: "phone.txt", mime: "text/plain" };
    const id = crypto.randomUUID(), action = hex(random(16));
    media.intent({ mediaActionId: action, manifest, intent: { accountGeneration: id, gatewayGeneration: id, deviceId: id, deviceGeneration: id, channelId: id, conversationId: id, clientMessageId: id, direction: "app_to_hermes", mediaKind: "document", mime: manifest.mime, filename: manifest.filename, size: plain.length, declaredSha256: manifest.sha256 } });
    phone.socket.send({ type: "blob_reserve", file_id: manifest.file_id, chunks: 1, recipients: [self.device.id] });
    expect(await phone.socket.next()).toEqual({ type: "blob_reserved" });
    await phone.blob("PUT", manifest, 0, await mediaSeal(manifest, 0, plain));
    await media.reconcile(action, client, () => {});
    expect(media.complete(manifest.file_id)).toEqual(plain);
    const event = JSON.parse(readFileSync(new URL("../../../relay/test/fixtures/app-contract/v3-durable-event-metadata-media.json", import.meta.url), "utf8")).sample;
    event.gatewayId = binding; event.conversation.gatewayId = binding;
    event.metadata.media = { ...event.metadata.media, mediaId: manifest.file_id, filename: manifest.filename, mime: manifest.mime, size: manifest.size, sha256: manifest.sha256 };
    transport.publish({ event, preview: null, notify_class: "silent", displayText: "", cron: null });
    await transport.flush(); await desktop.fetch();
    // The desktop learns the file key only by opening its connector envelope.
    const received = desktop.messages.find(m => m.operation === "media_manifest").body.manifest;
    expect(received).toEqual(manifest);
    expect(desktop.messages.some(m => m.operation === "event" && m.body.eventId === event.eventId && m.body.metadata.media.mediaId === received.file_id)).toBe(true);
    const downloaded = await desktop.blob("GET", received, 0);
    const opened = await mediaOpen(received, 0, downloaded);
    expect(opened).toEqual(plain); expect(hex(await sha(opened))).toBe(received.sha256);
    expect(codes).toContain("media_echo_inbound");
    expect(host.frames.filter(r => r.endpoint === self.device.id && r.input.type === "blob_reserve")).toHaveLength(0);
    expect(host.blobs.filter(r => r.endpoint === self.device.id && r.method === "PUT")).toHaveLength(0);
  } finally { phone.close(); desktop.close(); await transport?.close(); await host.close(); store.destroy(); db.close(); }
});
