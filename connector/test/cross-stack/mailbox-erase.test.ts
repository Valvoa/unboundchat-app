// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { fixture, type Fixture } from "../hardening/fixtures";
import { hostedMailbox } from "../support/hosted-mailbox";
import { WssMailboxClient } from "../../src/e2e/mailbox";
import { E2EAppTransport } from "../../src/e2e/transport";
import { buildEnvelope, newHeader } from "../../src/e2e/wire";

function deliveryAck(f: Fixture, sequence: number) {
  const outgoing = f.store.outgoing(f.binding, f.self.device.id).at(-1)
    ?? f.store.enqueue(f.binding, f.self, { kind: "app_v3", operation: "protocol_result" });
  const ack = { kind: "delivery_ack", epoch: outgoing.header.epoch, sender: f.self.device.id,
    through: outgoing.header.seq, envelope_id: outgoing.header.id, envelope_hash: f.store.fingerprint(outgoing) };
  return buildEnvelope(newHeader(f.store.list(f.binding), f.phone.device.id, sequence, ack), ack, f.store.list(f.binding), f.phone.signing);
}

// Both production runtimes finish their pump with dispatch and flush, including
// idle ticks with no engine reply. Poll alone deliberately performs no erasure.
async function pumpCycle(transport: E2EAppTransport, sender: string) {
  await transport.poll(sender, "connected_connector");
  await transport.drain();
  await idleTick(transport);
}

async function idleTick(transport: E2EAppTransport) {
  const clock = transport.services.clock as unknown as { advance(ms: number): void };
  await transport.drain(); await transport.flush();
  clock.advance(1000); await transport.flush();
  clock.advance(2000); await transport.flush();
  await transport.maintainMailbox();
}

function maintenance() {
  let now = 0;
  return {
    clock: { id: "cross-stack-erase", now: () => now, advance: (ms: number) => { now += ms; } },
  };
}

for (const replies of [true, false]) test(`real relay envelope usage returns to baseline after a connector burst (replies=${replies}), retaining exact receipts`, async () => {
  const f = await fixture(), host = hostedMailbox();
  let client: WssMailboxClient | undefined, phone: WssMailboxClient | undefined, transport: E2EAppTransport | undefined;
  try {
    host.box.provision({ binding: f.binding, connector: f.self.device, expires: Date.now() + 600000 });
    client = await WssMailboxClient.connect(host.url, f.binding, f.self, undefined, host.cert);
    await client.send({ type: "register", list: f.list }); await client.receive(); await client.close();
    client = await WssMailboxClient.connect(host.url, f.binding, f.self, undefined, host.cert);
    phone = await WssMailboxClient.connect(host.url, f.binding, f.phone, undefined, host.cert);
    // Count the connector's relay sockets on this test's own host: every socket
    // presents one auth proof. A global connect spy is shared by every test in
    // the process, and a timed-out body restoring it cleared another's history.
    const connectorConnections = () => host.frames.filter(frame => frame.endpoint === f.self.device.id && frame.input.type === "auth").length;
    const initialConnections = connectorConnections();
    const usage = () => host.storage.get("usage") ?? { envelopes: 0, bytes: 0, receipts: 0 };
    const baseline = usage(), logs: { code: string; count?: number }[] = [];
    transport = new E2EAppTransport(f.store, f.binding, f.self, client, (code, count) => logs.push({ code, ...(count === undefined ? {} : { count }) }), maintenance());
    transport.attach(f.app);
    const envelopes = Array.from({ length: 8 }, (_, index) => replies
      ? f.envelope("protocol", { maxVersion: 3, accept: [] }) : deliveryAck(f, index + 1));
    const receipts: any[] = [];
    for (const envelope of envelopes) {
      await phone.send({ type: "publish", envelope }); receipts.push(await phone.receive());
    }
    expect(usage().envelopes).toBe(baseline.envelopes + envelopes.length);
    await transport.poll(f.phone.device.id, "connected_connector");
    expect(f.store.through(f.binding, 1, f.phone.device.id)).toBe(8);
    expect(host.frames.filter(frame => frame.input.type === "erase")).toHaveLength(0);
    await transport.drain();
    await transport.flush();
    expect(host.frames.filter(frame => frame.input.type === "erase")).toHaveLength(0);
    await idleTick(transport);
    const published = host.frames.filter(frame => frame.endpoint === f.self.device.id && frame.input.type === "publish");
    if (replies) {
      expect(published.length).toBeGreaterThanOrEqual(8);
      // Flush publishes replies before maintenance. These are the phone's
      // recipient copies; release them too when measuring total relay usage.
      const firstErase = host.frames.findIndex(frame => frame.input.type === "erase");
      expect(host.frames.lastIndexOf(published.at(-1)!)).toBeLessThan(firstErase);
      await phone.send({ type: "fetch", epoch: 1, sender: f.self.device.id, after: 0, limit: 100 });
      const batch = await phone.receive();
      expect(batch.type).toBe("batch"); expect(batch.envelopes).toHaveLength(published.length);
      await phone.send({ type: "erase", epoch: 1, sender: f.self.device.id, through: batch.envelopes.at(-1).header.seq });
      expect(await phone.receive()).toEqual({ type: "erased" });
    } else expect(published).toHaveLength(0);
    expect(usage().envelopes).toBe(baseline.envelopes);
    expect(usage().bytes).toBe(baseline.bytes);
    expect(usage().receipts).toBe(baseline.receipts + envelopes.length + published.length);
    expect(logs).toContainEqual({ code: "mailbox_erase_envelopes", count: 8 });
    const connectorErases = () => host.frames.filter(frame => frame.endpoint === f.self.device.id && frame.input.type === "erase");
    expect(connectorErases().map(frame => frame.input)).toEqual([
      { type: "erase", epoch: 1, sender: f.phone.device.id, through: 8 },
    ]);
    // Recipient deletion must preserve publication identity and stream fences.
    await phone.send({ type: "publish", envelope: envelopes[0] });
    expect(await phone.receive()).toEqual(receipts[0]);
    expect(usage().envelopes).toBe(baseline.envelopes);
    await pumpCycle(transport, f.phone.device.id);
    expect(connectorErases()).toHaveLength(1);
    // The existing authenticated connector connection handles foreground and
    // every maintenance cycle; erasure must open no additional relay socket.
    expect(connectorConnections()).toBe(initialConnections);
  } finally { await transport?.close(); await client?.close(); await phone?.close(); await host.close(); await f.close(); }
  // Fixture setup plus the burst took up to 15 s unloaded on a 4-core sandbox,
  // past bun's 5 s default, and up to 63 s for both cases with every core busy.
}, 120_000);

test("real relay catch-up after restart releases ten historical epochs in two bounded cycles", async () => {
  const f = await fixture(), host = hostedMailbox();
  let client: WssMailboxClient | undefined, phone: WssMailboxClient | undefined, transport: E2EAppTransport | undefined;
  try {
    host.box.provision({ binding: f.binding, connector: f.self.device, expires: Date.now() + 600000 });
    client = await WssMailboxClient.connect(host.url, f.binding, f.self, undefined, host.cert);
    await client.send({ type: "register", list: f.list }); await client.receive(); await client.close();
    client = await WssMailboxClient.connect(host.url, f.binding, f.self, undefined, host.cert);
    phone = await WssMailboxClient.connect(host.url, f.binding, f.phone, undefined, host.cert);
    for (let epoch = 1; epoch <= 10; epoch++) {
      // Historical ACKs need no reply or new traffic to drive catch-up.
      const envelope = deliveryAck(f, 1);
      await phone.send({ type: "publish", envelope }); expect((await phone.receive()).type).toBe("stored");
      f.store.receive(envelope, f.self); // Legacy connector committed but never erased.
      const list = f.rotate();
      await client.send({ type: "register", list }); expect((await client.receive()).type).toBe("registered");
      await client.close(); await phone.close();
      client = await WssMailboxClient.connect(host.url, f.binding, f.self, undefined, host.cert);
      phone = await WssMailboxClient.connect(host.url, f.binding, f.phone, undefined, host.cert);
    }
    expect(host.storage.get("usage").envelopes).toBe(10);
    await f.reopen();
    transport = new E2EAppTransport(f.store, f.binding, f.self, client, () => {}, maintenance());
    transport.attach(f.app);
    await pumpCycle(transport, f.phone.device.id);
    expect(host.frames.filter(frame => frame.input.type === "erase")).toHaveLength(8);
    expect(host.storage.get("usage").envelopes).toBe(2);
    // The next hosted idle tick has no dirty sender to poll. Its unconditional
    // drain/flush still releases the remaining historical copies.
    const fetched = host.frames.filter(frame => frame.input.type === "fetch").length;
    await idleTick(transport);
    expect(host.frames.filter(frame => frame.input.type === "fetch")).toHaveLength(fetched);
    expect(host.frames.filter(frame => frame.input.type === "erase").map(frame => frame.input.epoch)).toEqual(Array.from({ length: 10 }, (_, i) => i + 1));
    expect(host.storage.get("usage").envelopes).toBe(0);
    expect(host.storage.get("usage").receipts).toBe(10);
  } finally { await transport?.close(); await client?.close(); await phone?.close(); await host.close(); await f.close(); }
});
