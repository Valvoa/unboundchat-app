// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { Database } from 'bun:sqlite';
import { DesktopLiveEndpoint } from '../../src/desktop/live-endpoint';
import { connectStockDisplay, type StockFactory } from '../../src/desktop/stock';
import { LocalMailbox } from '../../src/e2e/mailbox';
import { E2EStore } from '../../src/e2e/store';
import { createIdentity } from '../../src/e2e/pairing';
import { cat, hex, publicKey, random, unhex } from '../../src/e2e/crypto';
import { signList } from '../../src/e2e/wire';
import { openRpc } from '../../src/desktop/rpc';
import { DesktopCipher, desktopAck, openDesktopSetup, type DesktopSetup } from '../../../protocol/reference/ts/desktop-stream';
import { clientHandshake, fakeStock } from './fake-stock';
import { help, livePhone, takeOver } from './live-fixture';

async function harness(stockFactory?: StockFactory) {
  const db = new Database(':memory:'), store = new E2EStore(db, random(32)), box = new LocalMailbox(db), stock = fakeStock();
  const self = createIdentity(), a = createIdentity(), b = createIdentity(), owner = random(32), binding = 'gw-desktop-sweep';
  const list = signList({ v: 1, binding, epoch: 1, previous: '00'.repeat(32), owner_key: hex(publicKey('Ed25519', owner)), connector: self.device, devices: [a.device, b.device].sort((x, y) => x.id.localeCompare(y.id)) }, 'owner', owner);
  store.install(list, list.body.owner_key);
  box.provision({ binding, connector: self.device, expires: Date.now() + 60000 });
  const boot = await box.connect(binding, self); await boot.send({ type: 'register', list }); await boot.close();
  const logs: string[] = [];
  let pulls = 0;
  const mailbox = await box.connect(binding, self), send = mailbox.send.bind(mailbox);
  mailbox.send = async frame => { if (frame.type === 'live_pull') pulls++; await send(frame); };
  const endpoint = new DesktopLiveEndpoint({ binding, self, store, mailbox, current() {}, help: phone => [help(phone, binding)], stock: stockFactory ?? (() => connectStockDisplay(stock.origin, 'fixture', 'public-test-token')), log: code => logs.push(code) });
  let pa = await livePhone(box, binding, a, self, list);
  const pb = await livePhone(box, binding, b, self, list);
  await endpoint.start();
  return { endpoint, stock, logs, store, a, b, pb, binding, get pa() { return pa; }, get pulls() { return pulls; },
    async restart() { await pa.client.close(); pa = await livePhone(box, binding, a, self, list); },
    async close() { await endpoint.close(); await pa.client.close(); await pb.client.close(); stock.close(); store.destroy(); db.close(); },
  };
}
const watch = (generation: number) => ({ help: 'fixture-help', generation, control: false, previous: null, proof: null });

for (const stage of ['connect', 'observe']) test(`u4f8i: initial stock ${stage} failure permits a fresh retry but spends its generation`, async () => {
  let attempts = 0, closed = 0;
  const h = await harness(async () => {
    const first = ++attempts === 1;
    if (first && stage === 'connect') throw Error('stock_timeout_unknown');
    const control = await connectStockDisplay(h.stock.origin, 'fixture', 'public-test-token');
    return {
      ...control,
      call: (method, params) => { if (first) throw Error('stock_timeout_unknown'); return control.call(method, params); },
      close: () => { closed++; control.close(); },
    };
  });
  try {
    await h.pa.call('help', { generation: 1 });
    expect(await h.pa.call('request', watch(1))).toEqual({ ok: false, code: 'stock_timeout_unknown' });
    expect(await h.pa.call('request', watch(1))).toEqual({ ok: false, code: 'stale_epoch' });
    const retry = await h.pa.call('request', watch(2));
    expect(retry.ok).toBe(true);
    expect(retry.result.body.session_epoch).toBe(2);
    expect(attempts).toBe(2);
    if (stage === 'observe') expect(closed).toBeGreaterThan(0);
    expect(h.logs).toContain('desktop_request_unknown');
    expect(h.logs).toContain('desktop_reason_stock_timeout_unknown');
    expect(h.logs).toContain('desktop_error_type_native');
  } finally { await h.close(); }
});

for (const held of [false, true]) test(`obdv3: restarted phone gets fresh Watch with human lease ${held}`, async () => {
  const h = await harness();
  try {
    await h.pa.call('help', { generation: 1 });
    const first = (await h.pa.call('request', watch(1))).result as DesktopSetup;
    let old = first;
    if (held) old = await takeOver(h.pa, h.a, first);
    await h.restart();
    await h.pa.call('help', { generation: 2 });
    const fresh = await h.pa.call('request', watch(held ? 3 : 2));
    expect(fresh.ok).toBe(true);
    const setup = fresh.result as DesktopSetup;
    expect(setup.body.mode).toBe('watch');
    expect(setup.body.stream_id).not.toBe(old.body.stream_id);
    expect(setup.wrap.ct).not.toBe(old.wrap.ct);
    expect(h.stock.connections).toBe(1);
    expect(h.stock.lease.holder).toBe(held ? 'human' : 'agent');
    expect(h.stock.calls.filter(c => c.method === 'display.lease.release')).toHaveLength(0);
    expect((await h.pa.call('ack', { stream: old.body.stream_id, ack: await desktopAck(old, h.a.signing) })).ok).toBe(false);
    expect((await h.pa.call('ack', { stream: setup.body.stream_id, ack: await desktopAck(setup, h.a.signing) })).ok).toBe(true);
    const pins = { binding: h.binding, membership_epoch: setup.body.membership_epoch, list_hash: setup.body.list_hash, connector: h.endpoint.options.self.device, phone: h.a.device, session_epoch: setup.body.session_epoch, now: Date.now() };
    const key = await openDesktopSetup(setup, pins, h.a.encryption);
    const cipher = await DesktopCipher.create(setup.body, key, 'phone'); key.fill(0);
    try {
      const frame = await cipher.seal(cat(clientHandshake, unhex('0401000000000041')), pins);
      expect((await h.pa.call('write', { stream: setup.body.stream_id, frame })).ok).toBe(true);
      await Bun.sleep(20);
      expect(cat(...h.stock.input)).toEqual(clientHandshake);
    } finally { cipher.destroy(); }
    if (held) {
      expect((await h.pa.call('release', { stream: setup.body.stream_id })).ok).toBe(true);
      expect(h.stock.lease.holder).toBe('agent');
    }
    expect(h.logs).toContain('desktop_request_ok');
    expect(h.logs).toContain('desktop_stream_retired');
  } finally { await h.close(); }
});

test('obdv3: failed fresh Watch preserves the acknowledged human lease recovery handle', async () => {
  let failObserve = false;
  const h = await harness(async () => {
    const control = await connectStockDisplay(h.stock.origin, 'fixture', 'public-test-token');
    return { ...control, call: (method, params) => {
      if (failObserve && method === 'display.observe') throw Error('stock_timeout_unknown');
      return control.call(method, params);
    } };
  });
  try {
    await h.pa.call('help', { generation: 1 });
    const first = (await h.pa.call('request', watch(1))).result as DesktopSetup;
    const control = await takeOver(h.pa, h.a, first);
    failObserve = true;
    expect(await h.pa.call('request', watch(3))).toEqual({ ok: false, code: 'stock_timeout_unknown' });
    expect(h.stock.lease.holder).toBe('human');
    expect(h.stock.connections).toBe(1);
    expect((await h.pa.call('release', { stream: control.body.stream_id })).ok).toBe(true);
    expect(h.stock.lease.holder).toBe('agent');
    expect(h.logs).toContain('desktop_request_unknown');
    expect(h.logs).toContain('desktop_reason_stock_timeout_unknown');
    expect(h.logs).toContain('desktop_release_ok');
  } finally { await h.close(); }
});

test('0iavj: a stalled stock open cannot block another phone Hand back', async () => {
  let calls = 0, unblock!: () => void, started!: () => void;
  const waiting = new Promise<void>(resolve => { unblock = resolve; });
  const entered = new Promise<void>(resolve => { started = resolve; });
  const h = await harness(async () => {
    if (++calls === 2) { started(); await waiting; }
    return connectStockDisplay(h.stock.origin, 'fixture', 'public-test-token');
  });
  let pending: Promise<any> | undefined, release: Promise<any> | undefined;
  try {
    await h.pb.call('help', { generation: 1 });
    const first = (await h.pb.call('request', watch(1))).result as DesktopSetup;
    const control = await takeOver(h.pb, h.b, first);
    await h.pa.call('help', { generation: 1 });
    pending = h.pa.call('request', watch(1)); await entered;
    release = h.pb.call('release', { stream: control.body.stream_id });
    const result = await Promise.race([release, Bun.sleep(250).then(() => ({ blocked: true }))]);
    expect(result).toMatchObject({ ok: true });
    expect(h.stock.lease.holder).toBe('agent');
    expect(h.logs).toContain('desktop_release_ok');
  } finally { unblock(); await Promise.allSettled([pending, release]); await h.close(); }
});

test('0iavj: bounded per-phone queues preserve replies and reject excess work with diagnostics', async () => {
  let unblock!: () => void, started!: () => void;
  const waiting = new Promise<void>(resolve => { unblock = resolve; });
  const entered = new Promise<void>(resolve => { started = resolve; });
  const h = await harness(async () => { started(); await waiting; return connectStockDisplay(h.stock.origin, 'fixture', 'public-test-token'); });
  try {
    await h.pa.call('help', { generation: 1 });
    const ids: string[] = [];
    const outgoingPins = { ...h.pa.pins, self: h.endpoint.options.self.device, peer: h.a.device };
    for (let i = 0; i < 13; i++) {
      const packet = h.pa.packet(i === 0 ? 'request' : 'help', i === 0 ? watch(1) : { generation: 1 });
      ids.push(openRpc(outgoingPins, h.endpoint.options.self, packet).id);
      await h.pa.client.send({ type: 'live_send', recipient: h.endpoint.options.self.device.id, packet }); await h.pa.client.receive();
      if (i === 0) await entered;
      await Bun.sleep(20);
    }
    const until = Date.now() + 1000;
    while (!h.logs.includes('desktop_reason_desktop_busy') && Date.now() < until) await Bun.sleep(10);
    expect(h.logs).toContain('desktop_packet_blocked');
    expect(h.logs).toContain('desktop_reason_desktop_busy');
    expect(h.logs).toContain('desktop_error_type_native');
    expect(h.logs.filter(code => code === 'desktop_request_started')).toHaveLength(1);
    expect((await h.pb.call('help', { generation: 1 })).ok).toBe(true);
    unblock();
    const replies: { id: string; sequence: number }[] = [];
    const deadline = Date.now() + 1000;
    while (replies.length < 8 && Date.now() < deadline) {
      await h.pa.client.send({ type: 'live_pull' }); const reply = await h.pa.client.receive();
      if (reply.packet) {
        const rpc = openRpc(h.pa.pins, h.a, reply.packet);
        expect((rpc.body as any).ok).toBe(true);
        replies.push({ id: rpc.id, sequence: rpc.sequence });
      } else await Bun.sleep(10);
    }
    expect(replies.map(r => r.id)).toEqual(ids.slice(0, 8));
    expect(replies.map(r => r.sequence)).toEqual(Array.from({ length: 8 }, (_, i) => i + 2));
  } finally { unblock(); await h.close(); }
});

test('0iavj: channel replacement fences in-flight and queued old operations', async () => {
  let attempts = 0, unblock!: () => void, started!: () => void;
  const waiting = new Promise<void>(resolve => { unblock = resolve; });
  const entered = new Promise<void>(resolve => { started = resolve; });
  const h = await harness(async () => {
    if (++attempts === 1) { started(); await waiting; }
    return connectStockDisplay(h.stock.origin, 'fixture', 'public-test-token');
  });
  let admission: Promise<any> | undefined;
  try {
    await h.pa.call('help', { generation: 1 });
    for (const generation of [1, 2]) {
      await h.pa.client.send({ type: 'live_send', recipient: h.endpoint.options.self.device.id, packet: h.pa.packet('request', watch(generation)) }); await h.pa.client.receive();
      if (generation === 1) await entered;
    }
    await h.restart();
    admission = h.pa.call('help', { generation: 2 });
    const deadline = Date.now() + 1000;
    while (h.store.get<number>(h.binding, 'desktop_connection', h.a.device.id) !== 2 && Date.now() < deadline) await Bun.sleep(10);
    expect(h.store.get(h.binding, 'desktop_connection', h.a.device.id)).toBe(2);
    unblock();
    expect((await admission).ok).toBe(true);
    expect((await h.pa.call('request', watch(2))).ok).toBe(true);
    expect(attempts).toBe(2);
    expect(h.logs).toContain('desktop_reason_desktop_retired');
    expect(h.logs).toContain('desktop_request_failed');
  } finally { unblock(); await Promise.allSettled([admission]); await h.close(); }
});

test('2yk7j: unused desktop polling backs off, and admission restores active polling', async () => {
  const h = await harness();
  try {
    await Bun.sleep(800);
    expect(h.pulls).toBeLessThan(15);
    const before = Date.now();
    await h.pa.call('help', { generation: 1 });
    const opened = await h.pa.call('request', watch(1));
    expect(opened.ok).toBe(true);
    expect(Date.now() - before).toBeLessThan(600);
    const active = h.pulls;
    await Bun.sleep(160);
    expect(h.pulls - active).toBeGreaterThan(5);
    expect(h.logs).toContain('desktop_live_poll_idle');
    expect(h.logs).toContain('desktop_live_poll_active');
  } finally { await h.close(); }
});

test('22lix STOP evidence: five stock chunks overflow current bridge and retire every byte', async () => {
  const sockets: MockSocket[] = [];
  class MockSocket {
    static OPEN = 1;
    readyState = 1; binaryType = ''; bufferedAmount = 0;
    onopen?: () => void; onmessage?: (event: { data: string | ArrayBuffer }) => void;
    onclose?: () => void; onerror?: () => void;
    closes: number[] = [];
    constructor(_url: URL | string) { sockets.push(this); queueMicrotask(() => this.onopen?.()); }
    close(code: number) { this.closes.push(code); this.readyState = 3; }
    send() {}
    emit(bytes: Uint8Array) { this.onmessage?.({ data: bytes.slice().buffer }); }
  }
  const original = globalThis.WebSocket;
  globalThis.WebSocket = MockSocket as unknown as typeof WebSocket;
  let control: Awaited<ReturnType<typeof connectStockDisplay>> | undefined;
  try {
    control = await connectStockDisplay('http://127.0.0.1', 'fixture', 'test-token');
    const rfb = await control.consume({ ticket: 'one-use', path: '/api/display/ws', viewer_id: 'viewer' });
    const socket = sockets[1]!;
    for (let i = 0; i < 4; i++) socket.emit(new Uint8Array(65536).fill(i + 1));
    expect(socket.closes).toHaveLength(0);
    socket.emit(new Uint8Array(65536).fill(5));
    // Deliberate unresolved reproducer: bounded retirement must never splice bytes.
    expect(await rfb.read()).toBeNull();
    expect(socket.closes).toContain(1011);
    socket.emit(Uint8Array.of(9));
    expect(await rfb.read()).toBeNull();
  } finally { control?.close(); globalThis.WebSocket = original; }
});
