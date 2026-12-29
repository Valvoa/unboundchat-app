// SPDX-License-Identifier: MIT
import { expect, setDefaultTimeout, test } from "bun:test";
import { Database } from "bun:sqlite";
import { join } from "node:path";
import { E2EAppTransport } from "../../src/e2e/transport";
import { E2EStore } from "../../src/e2e/store";
import { EncryptedMedia } from "../../src/e2e/media";
import { fixture, CANARIES } from "./fixtures";
import { faultProxy } from "./fault-proxy.fixture";

// This bound is not the property under test because retained bytes and once-only recovery are asserted after wire events, not within a case latency budget.
setDefaultTimeout(120_000);

for (const mode of ["close_wss", "drop_committed_reply", "503", "hang_reads"] as const) {
  test(`F_proxy_${mode}: retained exact outbox, honest unknown and once-only recovery after backend restart`, async () => {
    const f = await fixture(), proxy = await faultProxy(f);
    let transport: E2EAppTransport | undefined;
    const db = new Database(join(f.dir, "receiver.sqlite")), receiver = new E2EStore(db, f.key);
    try {
      receiver.install(f.list, f.list.body.owner_key);
      const requestId = crypto.randomUUID();
      const result = f.hermes().handle(f.binding, requestId, { op: "send", chat_id: f.channel, content: CANARIES[0], metadata: {} });
      f.transport.publish(result.delivery!);
      const saved = f.store.outgoing(f.binding, f.self.device.id);
      
      const client = await proxy.connect();
      // Bound the receipt after the intended wire fault, rather than racing
      // 60 ms against proxy scheduling or an earlier successful publication.
      const mailbox = mode === "close_wss" || mode === "drop_committed_reply" ? proxy.receiptBarrier(client) : client;
      
      transport = new E2EAppTransport(f.store, f.binding, f.self, mailbox, code => f.codes.push(code), { receiptTimeoutMs: 60 });
      await proxy.mode(mode, saved.at(-1)!.header.id);
      if (mode === "503") {
        await expect(proxy.connect()).rejects.toThrow("mailbox_unavailable");
      } else if (mode === "hang_reads") {
        transport.attach(f.app);
        await expect(transport.poll(f.phone.device.id)).rejects.toThrow("mailbox_timeout_unknown");
      } else {
        await expect(transport.flush()).rejects.toThrow(mode === "close_wss" ? "mailbox_closed" : "mailbox_receipt_timeout");
        expect(f.codes).toContain(mode === "close_wss" ? "mailbox_receipt_failed" : "mailbox_receipt_timeout");
        expect(f.mailboxDb.query("SELECT COUNT(*) AS n FROM mb_envelopes").get()).toEqual({ n: saved.length });
      }
      
      expect(f.store.outgoing(f.binding, f.self.device.id)).toEqual(saved);
      expect(f.core.db.query("SELECT COUNT(*) AS n FROM e2e_acks").get()).toEqual({ n: 0 });
      expect(receiver.entries(f.binding, "inbox")).toHaveLength(0);
      await transport.close(); transport = undefined;
      await proxy.mode("normal"); await proxy.restartBackend(); await f.reopen(); 
      const recovered = await proxy.connect();
      transport = new E2EAppTransport(f.store, f.binding, f.self, recovered, code => f.codes.push(code), { receiptTimeoutMs: 1000 });
      await transport.flush(); 
      expect(f.store.outgoing(f.binding, f.self.device.id)).toEqual(saved);
      const device = await proxy.connect(f.phone);
      try {
        await device.send({ type: "fetch", epoch: 1, sender: f.self.device.id, after: 0, limit: 100 });
        const batch = await device.receive();
        expect(batch.envelopes).toEqual(saved);
        const ids: string[] = [];
        for (let replay = 0; replay < 2; replay++) for (const envelope of batch.envelopes) {
          const result = receiver.receive(envelope, f.phone);
          if (!result.duplicate && result.payload.operation === "event") ids.push(result.payload.body.eventId);
        }
        expect(ids).toEqual([result.delivery!.event.eventId]);
      } finally { await device.close(); }
      expect(f.mailboxDb.query("SELECT COUNT(*) AS n FROM mb_envelopes").get()).toEqual({ n: saved.length });
      f.privacy(); 
    } finally { await transport?.close(); receiver.destroy(); db.close(); await proxy.close(); await f.close(); }
  }, 120_000);
}

test("F_proxy_block_blobs: inaccessible ciphertext stays owed across restart until verified", async () => {
  const f = await fixture(), proxy = await faultProxy(f);
  const path = join(f.dir, "media-receiver.sqlite");
  let db = new Database(path), receiver = new E2EStore(db, f.key);
  let client = await proxy.connect(), device = await proxy.connect(f.phone);
  try {
    receiver.install(f.list, f.list.body.owner_key); client.pinEpoch(1); device.pinEpoch(1);
    const media = new EncryptedMedia(f.store, f.binding), plain = new TextEncoder().encode(CANARIES[1]);
    const prepared = media.prepare(plain, "synthetic.txt", "text/plain"), m = prepared.manifest;
    await client.send({ type: "blob_reserve", file_id: m.file_id, chunks: m.chunks, recipients: [f.phone.device.id] });
    for (let i = 0; i < prepared.chunks.length; i++) await client.blob("PUT", m.file_id, i, prepared.chunks[i]!);
    receiver.put(f.binding, "media_manifest", m.file_id, m);
    await proxy.mode("block_blobs");
    await expect(device.blob("GET", m.file_id, 0)).rejects.toThrow("blob_transport_refused");
    expect(() => new EncryptedMedia(receiver, f.binding).complete(m.file_id)).toThrow("media_incomplete");
    expect(receiver.entries(f.binding, "media_chunk")).toHaveLength(0);
    expect(f.core.db.query("SELECT COUNT(*) AS n FROM e2e_acks").get()).toEqual({ n: 0 });
    await client.close(); await device.close();
    receiver.destroy(); db.close();
    db = new Database(path); receiver = new E2EStore(db, f.key);
    expect(() => new EncryptedMedia(receiver, f.binding).complete(m.file_id)).toThrow("media_incomplete");
    await proxy.mode("normal"); await proxy.restartBackend();
    client = await proxy.connect(); device = await proxy.connect(f.phone); device.pinEpoch(1);
    const chunk = await device.blob("GET", m.file_id, 0);
    new EncryptedMedia(receiver, f.binding).chunk(m.file_id, 0, chunk!);
    expect(new EncryptedMedia(receiver, f.binding).complete(m.file_id)).toEqual(plain);
    f.privacy();
  } finally { await client.close(); await device.close(); receiver.destroy(); db.close(); await proxy.close(); await f.close(); }
});
