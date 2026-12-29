// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { Database } from "bun:sqlite";
import { mkdirSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { join } from "node:path";
import { DeliveryStore } from "../../src/core/store";
import { Application } from "../../src/core/application";
import { MediaService } from "../../src/core/media";
import { HermesTitleSync } from "../../src/core/hermes-title-sync";
import { E2EStore } from "../../src/e2e/store";
import { createIdentity, saveIdentity } from "../../src/e2e/pairing";
import { E2EAppTransport } from "../../src/e2e/transport";
import { LocalMailbox } from "../../src/e2e/mailbox";
import { hex, publicKey, random } from "../../src/e2e/crypto";
import { signList, buildEnvelope, newHeader, openEnvelope } from "../../src/e2e/wire";
import { isV3Contract } from "../../../relay/src/conversation-protocol";

test("the frozen E2E path encrypts the title hint and the refreshed conversation descriptor", async () => {
  const scratch = join(import.meta.dir, ".scratch"); mkdirSync(scratch, { recursive: true });
  const dir = mkdtempSync(join(scratch, "hermes-title-")), core = new DeliveryStore(join(dir, "connector"));
  const binding = core.createBinding("default").binding.id, root = core.binding(binding).root_id;
  const store = new E2EStore(core.db, random(32)), self = createIdentity(), device = createIdentity(true), owner = random(32);
  const list = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: hex(publicKey("Ed25519", owner)),
    connector: self.device, devices: [device.device] }, "owner", owner);
  saveIdentity(store, binding, self); store.install(list, list.body.owner_key); core.encryptReceipts(store);
  const mailboxDb = new Database(":memory:"), mailbox = new LocalMailbox(mailboxDb);
  mailbox.provision({ binding, connector: self.device, expires: Date.now() + 600000 });
  const initial = await mailbox.connect(binding, self); await initial.send({ type: "register", list }); await initial.close();
  const client = await mailbox.connect(binding, self);
  const transport = new E2EAppTransport(store, binding, self, client, () => {}, { ownerId: core.binding(binding).owner_id });
  const app = new Application(core, transport, new MediaService(core), () => {}); transport.attach(app);
  const scope = transport.enrollScope(device.device.id), conversationId = crypto.randomUUID();
  core.putConversation({ ...core.conversation(binding, root), conversationId, threadId: conversationId,
    legacyChannelId: null, parentConversationId: root, origin: "user" });
  const db = new Database(join(dir, "state.db"));
  db.exec(readFileSync(join(import.meta.dir, "../fixtures/hermes-sessions.sql"), "utf8"));
  db.query("INSERT INTO sessions(id,source,chat_id,thread_id,started_at,title,title_source) VALUES('session','relay',?,?,1,'PRIVATE_E2E_TITLE','llm')")
    .run(root, conversationId);
  let tick!: () => void;
  const sync = new HermesTitleSync(core, transport, { home: dir }, { schedule(run) { tick = run; return () => {}; } });
  const decoded = () => store.outgoing(binding, self.device.id).map(envelope => openEnvelope(envelope, device.device.id, device.encryption, list));
  try {
    sync.afterReply({ event: { eventId: crypto.randomUUID(), sequence: 1, createdAt: Date.now(), type: "message_created",
      gatewayId: binding, channelId: root, conversationId, messageId: crypto.randomUUID(), direction: "hermes_to_app",
      content: "reply", metadata: { version: 2, contentKind: "text", textFormat: "plain" }, conversation: core.conversation(binding, conversationId) },
      notify_class: "final", preview: null, displayText: "reply", cron: null });
    tick();
    const hint = decoded().find(message => message.operation === "live");
    expect(isV3Contract("LiveFrame", hint.body)).toBe(true);
    expect(hint.body.event.type).toBe("topology_changed");
    const accept = app.profile(binding, scope.deviceId, scope.deviceGeneration).capabilities.join(",");
    const requestId = hex(random(16)), payload = { kind: "app_v3", operation: "conversations", request_id: requestId,
      scope, body: { query: { protocolVersion: 3, ...scope, accept, after: 0, limit: 50 } }, preview: null };
    await transport.receive(buildEnvelope(newHeader(list, device.device.id, 1, payload), payload, list, device.signing));
    const response = decoded().find(message => message.request_id === requestId);
    expect(response.operation).toBe("conversations_result");
    expect(isV3Contract("ConversationListPage", response.body)).toBe(true);
    expect(response.body.conversations.find((conversation: any) => conversation.conversationId === conversationId))
      .toMatchObject({ title: "PRIVATE_E2E_TITLE", revision: 2 });
    expect(JSON.stringify(store.outgoing(binding, self.device.id))).not.toContain("PRIVATE_E2E_TITLE");
    expect(core.logs(100).join()).not.toContain("PRIVATE_E2E_TITLE");
  } finally {
    sync.close(); await transport.close(); db.close(); store.destroy(); core.close(); mailboxDb.close();
    rmSync(dir, { recursive: true, force: true });
  }
});
