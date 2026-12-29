// SPDX-License-Identifier: MIT
import { Database } from "bun:sqlite";
import { join } from "node:path";
import { HermesActions } from "../../src/core/hermes-actions";
import { MediaService } from "../../src/core/media";
import { Application } from "../../src/core/application";
import { DeliveryStore } from "../../src/core/store";
import { startServer } from "../../src/core/server";
import { E2EStore } from "../../src/e2e/store";
import { E2EAppTransport } from "../../src/e2e/transport";
import { loadIdentity } from "../../src/e2e/pairing";
import { LocalMailbox, WssMailboxClient, transportProof } from "../../src/e2e/mailbox";
import { unhex } from "../../src/e2e/crypto";

// An owned child, not another stock-Hermes runner. Keys travel over private IPC.
process.on("message", message => {
  if (message && typeof message === "object" && "kind" in message && message.kind === "init")
    void run(message).catch(error => {
      process.send?.({ kind: "child_failed", code: /^[A-Za-z_]{1,64}$/.test(error?.code) ? error.code : "child_start_failed" });
      process.exit(1);
    });
});
async function run(message: any) {
  if (message.kind !== "init") throw Error("invalid_test_command");
  const core = new DeliveryStore(message.dir), store = new E2EStore(core.db, unhex(message.key));
  const binding = core.bindings()[0]!.id, self = loadIdentity(store, binding);
  core.encryptReceipts(store);
  // Synchronous barriers deliberately leave the transaction open. SIGKILL,
  // rather than graceful close or a thrown exception, exercises WAL recovery.
  const barrier = (name: string) => {
    if (message.mode !== `boundary:${name}`) return;
    process.send?.({ kind: name });
    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0);
  };
  if (message.mode.startsWith("boundary:receive_")) {
    barrier("receive_before_commit");
    store.transaction(() => { store.receive(message.envelope, self); barrier("receive_during_commit"); });
    barrier("receive_after_commit");
    const db = new Database(join(message.dir, "mailbox.sqlite")), box = new LocalMailbox(db);
    const client = await box.connect(binding, self);
    let tick = 0;
    const transport = new E2EAppTransport(store, binding, self, {
      async send(frame) { await client.send(frame); if (frame.type === "publish") await client.receive(); },
      receive: () => client.receive(), close: () => client.close(),
    }, code => core.log(code), { clock: { id: "crash", now: () => tick } });
    transport.attach(new Application(core, transport, new MediaService(core), () => {}));
    await transport.receive(message.envelope);
    tick = 1000; await transport.flush(); barrier("receive_after_ack");
    throw Error("test_boundary_not_reached");
  }
  if (message.mode === "boundary:socket_after_send") {
    const client = await WssMailboxClient.connect(message.envelope.url, binding, self, undefined, message.envelope.cert);
    const transport = new E2EAppTransport(store, binding, self, client, code => core.log(code));
    const actions = new HermesActions(core, new MediaService(core), transport);
    const result = actions.handle(binding, message.envelope.requestId, message.envelope.action);
    transport.publish(result.delivery!);
    await client.send({ type: "publish", envelope: store.outgoing(binding, self.device.id)[0]! });
    barrier("socket_after_send");
    throw Error("test_boundary_not_reached");
  }
  if (message.mode.startsWith("boundary:")) {
    const db = new Database(join(message.dir, "mailbox.sqlite")), box = new LocalMailbox(db);
    const challenge = box.challenge(binding, self.device.id);
    const session = box.authenticate(transportProof(challenge, self, box.origin, binding), challenge);
    const client = await box.connect(binding, self);
    const transport = new E2EAppTransport(store, binding, self, client, code => core.log(code));
    const actions = new HermesActions(core, new MediaService(core), transport);
    barrier("log_before_commit");
    const result = core.transaction(() => {
      const result = actions.handle(binding, message.envelope.requestId, message.envelope.action);
      barrier("log_during_commit"); return result;
    });
    barrier("log_after_commit");
    store.transaction(() => { transport.publish(result.delivery!); barrier("enqueue_during_commit"); });
    barrier("socket_before_send");
    for (const envelope of store.outgoing(binding, self.device.id)) {
      // The mailbox transaction is nested only in this owned fault fixture.
      db.transaction(() => { box.frame(session, { type: "publish", envelope }); barrier("mailbox_during_commit"); })();
      barrier("mailbox_after_commit");
    }
    barrier("stored_after_reply");
    throw Error("test_boundary_not_reached");
  }
  if (message.mode === "receive") {
    store.receive(message.envelope, self);
    process.send?.({ kind: "receive_committed" });
    // Parent kills the process here: there is no transport ACK or graceful close.
    await new Promise<void>(() => {});
    return;
  }
  const mailboxDb = new Database(join(message.dir, "mailbox.sqlite")), mailbox = new LocalMailbox(mailboxDb);
  const client = await mailbox.connect(binding, self);
  const transport = new E2EAppTransport(store, binding, self, {
    async send(frame) { await client.send(frame); if (frame.type === "publish") await client.receive(); },
    receive: () => client.receive(), close: () => client.close(),
  }, code => core.log(code));
  let flushing = Promise.resolve();
  const running = await startServer({ dataDir: message.dir, listen: { host: "127.0.0.1", port: 0 } }, core, {
    async afterCommit(direction) {
      if (direction === "hermes" && message.mode === "reply") {
        process.send?.({ kind: "reply_committed" });
        await new Promise<void>(() => {});
      }
    },
    transport: () => ({
      attach: port => transport.attach(port), transient: (id, event) => transport.transient(id, event),
      publish(delivery) {
        transport.publish(delivery);
        if ("interrupted" in delivery.event.metadata && delivery.event.metadata.interrupted === true) process.send?.({ kind: "stream_interrupted" });
        if (message.mode === "enqueue") { process.send?.({ kind: "outbound_enqueued" }); return; }
        flushing = flushing.then(() => transport.flush()).then(() => { process.send?.({ kind: "mailbox_accepted" }); });
      },
      async close() { await flushing; await transport.close(); store.destroy(); mailboxDb.close(); },
    }),
  });
  process.send?.({ kind: "ready", url: running.listenUrl });
  process.on("message", stop => { if (stop === "stop") void running.stop().then(() => process.exit(0)); });
}
