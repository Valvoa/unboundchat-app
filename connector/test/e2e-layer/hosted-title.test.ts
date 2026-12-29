// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { join } from "node:path";
import { DeliveryStore } from "../../src/core/store";
import { Application } from "../../src/core/application";
import { MediaService } from "../../src/core/media";
import { E2EStore } from "../../src/e2e/store";
import { E2EAppTransport } from "../../src/e2e/transport";
import { WssMailboxClient } from "../../src/e2e/mailbox";
import { createIdentity, saveIdentity } from "../../src/e2e/pairing";
import { hex, publicKey, random } from "../../src/e2e/crypto";
import { signList } from "../../src/e2e/wire";
import { AppDevice } from "../support/app-device";
import { hostedMailbox } from "../support/hosted-mailbox";

test("hosted topology hint survives a disconnected phone and arrives through durable fetch", async () => {
  const host = hostedMailbox();
  const scratch = join(import.meta.dir, ".scratch"); mkdirSync(scratch, { recursive: true });
  const dir = mkdtempSync(join(scratch, "hosted-title-")), core = new DeliveryStore(dir);
  const binding = core.createBinding("default").binding.id, root = core.binding(binding).root_id;
  const store = new E2EStore(core.db, random(32)), self = createIdentity(), owner = random(32);
  const phone = await new AppDevice(host.url, host.cert, binding).init();
  const list = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: hex(publicKey("Ed25519", owner)),
    connector: self.device, devices: [phone.device] }, "owner", owner);
  phone.list = list;
  store.install(list, list.body.owner_key); saveIdentity(store, binding, self);
  host.box.provision({ binding, connector: self.device, expires: Date.now() + 600000 });
  let client = await WssMailboxClient.connect(host.url, binding, self, undefined, host.cert, "hosted");
  await client.send({ type: "register", list }); await client.receive(); await client.close();
  client = await WssMailboxClient.connect(host.url, binding, self, undefined, host.cert, "hosted");
  const transport = new E2EAppTransport(store, binding, self, client, code => core.log(code), { ownerId: core.binding(binding).owner_id });
  const app = new Application(core, transport, new MediaService(core), () => {}); transport.attach(app);
  phone.scope = transport.enrollScope(phone.device.id);
  try {
    await phone.connect();
    phone.close();
    const current = core.conversation(binding, root);
    core.putConversation({ ...current, title: "PRIVATE-HOSTED-TITLE", revision: current.revision + 1 });
    transport.transient(binding, { version: 2, type: "topology_changed", topologyRevision: core.number(binding, "topology") });
    await transport.flush();
    expect(phone.messages).toHaveLength(0);
    await phone.connect();
    await phone.fetch();
    const hint = phone.messages.find(m => m.operation === "live");
    expect(hint.body).toEqual({ type: "live", event: { version: 2, type: "topology_changed", topologyRevision: core.number(binding, "topology") } });
    const accept = app.profile(binding, phone.scope.deviceId, phone.scope.deviceGeneration).capabilities.join(",");
    const sent = await phone.send("conversations", { query: { protocolVersion: 3, ...phone.scope, accept, after: 0, limit: 100 } });
    await transport.poll(phone.device.id); await transport.flush(); await phone.fetch();
    expect(phone.messages.find(m => m.request_id === sent.request_id).body.conversations[0])
      .toMatchObject({ title: "PRIVATE-HOSTED-TITLE", revision: current.revision + 1 });
    expect(host.frames.some(frame => frame.input.type === "fetch" && frame.endpoint === phone.device.id)).toBe(true);
    expect(JSON.stringify(host.frames)).not.toContain("PRIVATE-HOSTED-TITLE");
    expect(core.logs(100).join()).not.toContain("PRIVATE-HOSTED-TITLE");
  } finally {
    phone.close(); await transport.close(); await host.close(); store.destroy(); core.close(); rmSync(dir, { recursive: true, force: true });
  }
}, 30000);
