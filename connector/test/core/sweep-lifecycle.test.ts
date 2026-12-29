// SPDX-License-Identifier: MIT
import { expect, spyOn, test } from 'bun:test';
import { mkdtempSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { createConnectorCore } from '../../src/core';
import { DeliveryStore } from '../../src/core/store';
import { LoopbackDevTransport } from '../../src/core/dev-transport';
import { HermesActions } from '../../src/core/hermes-actions';
import { MediaService } from '../../src/core/media';
import { HermesApprovals } from '../../src/core/hermes-approvals';
import { harness } from './helpers';
import { Application } from '../../src/core/application';
import { devToken } from '../../src/shared/security';

function deferred<T>() {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>(r => { resolve = r; });
  return { promise, resolve };
}

test('deleting a streaming thread retires only its stream and survives restart', async () => {
  const h = await harness('sweep-delete-stream');
  try {
    await h.register(); const root = await h.root(), peer = await h.connect();
    const created = await peer.action({ op: 'thread_create', chat_id: root.channelId, thread_name: 'Thread' });
    const removedAction = { op: 'send', chat_id: root.channelId, content: 'partial removed', metadata: { streaming: true, thread_id: created.thread_id } };
    const requestId = crypto.randomUUID();
    const removed = await peer.action(removedAction, requestId);
    const surviving = await peer.action({ op: 'send', chat_id: root.channelId, content: 'partial surviving', metadata: { streaming: true } });
    const thread = (await (await h.request('/conversations?after=0')).json() as any).conversations.find((c: any) => c.threadId === created.thread_id);
    expect((await h.request(`/conversations/${thread.conversationId}`, 'DELETE', { channelId: root.channelId, expectedRevision: thread.revision, clientActionId: crypto.randomUUID() })).status).toBe(200);
    // Simulate a process restart with an open receipt rather than relying on
    // the socket close callback to complete the surviving stream first.
    const store = new DeliveryStore(h.dir);
    try {
      expect(store.receipt<any>(h.credentials.gatewayId, 'hermes_stream', surviving.message_id, 'stream')!.value.state).toBe('open');
      await h.restart();
      expect(store.receipt<any>(h.credentials.gatewayId, 'hermes_stream', removed.message_id, 'stream')!.value.state).toBe('deleted');
      expect(store.logs(100).join()).toContain('hermes_streams_retired');
    } finally { store.close(); }
    const reconnected = await h.connect();
    expect(await reconnected.action(removedAction, requestId)).toEqual(removed);
    let page = await (await h.request('/events?after=0')).json() as any;
    if (page.kind === 'gap') page = await (await h.request(`/events?after=${page.nextCursor}`)).json();
    const events = page.events;
    expect(events.some((e: any) => e.messageId === removed.message_id)).toBe(false);
    expect(events.find((e: any) => e.messageId === surviving.message_id && e.type === 'message_edited').metadata.interrupted).toBe(true);
  } finally { await h.cleanup(); }
});

for (const cleanupFailure of [false, true]) test(`listener failure closes initialized approval owners and transport before SQLite cleanupFailure=${cleanupFailure}`, async () => {
  const dir = mkdtempSync(join(import.meta.dir, '.sweep-listener-'));
  const occupied = Bun.serve({ hostname: '127.0.0.1', port: 0, fetch: () => new Response('occupied') });
  const original = HermesApprovals.prototype.close;
  let ownersClosed = 0, transportClosed = false;
  const owners: HermesApprovals[] = [];
  const close = spyOn(HermesApprovals.prototype, 'close').mockImplementation(async function (this: HermesApprovals) {
    await original.call(this); ownersClosed++;
  });
  const core = createConnectorCore({ transport: store => ({ attach(app) { expect(app).toBeInstanceOf(Application); owners.push((app as Application).hermesApprovals!, (app as Application).hermesClarify!); }, publish() {}, transient() {}, async close() {
    expect(ownersClosed).toBe(2); expect(store.logs(100).join()).toContain('connector_start_failed'); transportClosed = true;
    if (cleanupFailure) throw Error('synthetic_close_failure');
  } }) });
  try {
    await expect(core.startConnector({ devPlaintext: true, dataDir: dir, listen: { host: '127.0.0.1', port: occupied.port! } })).rejects.toThrow();
    expect(ownersClosed).toBe(2); expect(transportClosed).toBe(true);
    if (cleanupFailure) expect((await core.readLog(dir, 100)).join()).toContain('connector_start_cleanup_failed');
  } finally { close.mockRestore(); for (const owner of owners) await original.call(owner); await occupied.stop(true); rmSync(dir, { recursive: true, force: true }); }
});

test('stop cancels and joins a Hermes media frame before database closure', async () => {
  let store!: DeliveryStore;
  const h = await harness('sweep-frame-stop', { transport(core) {
    store = core; return new LoopbackDevTransport(devToken(core.dataDir));
  } });
  const started = deferred<void>(), release = deferred<Response>();
  const originalFetch = globalThis.fetch;
  let signal: AbortSignal | undefined, closed = false;
  const closeStore = store.close.bind(store);
  // Keep SQLite inspectable on the red implementation, so a late frame does
  // not turn the expected assertion failure into an unhandled rejection.
  store.close = () => { closed = true; };
  const codes: string[] = [], originalLog = store.log.bind(store);
  store.log = (code, count) => { expect(closed).toBe(false); codes.push(code); originalLog(code, count); };
  const fetchMock = spyOn(globalThis, 'fetch').mockImplementation(((url: any, init: any) => {
    if (String(url) !== 'http://127.0.0.1:1/held') return originalFetch(url, init);
    signal = init.signal; started.resolve();
    return Promise.race([release.promise, new Promise<Response>((_, reject) => signal!.addEventListener('abort', () => reject(new DOMException('cancelled', 'AbortError')), { once: true }))]);
  }) as typeof fetch);
  try {
    const peer = await h.connect();
    const root = store.binding(h.credentials.gatewayId).root_id;
    peer.send({ type: 'outbound', requestId: crypto.randomUUID(), action: { op: 'send_media', chat_id: root, source_url: 'http://127.0.0.1:1/held', media_kind: 'document', filename: 'file.txt', content: '' } });
    await started.promise;
    await h.running.stop();
    expect(signal!.aborted).toBe(true);
    expect(codes).toContain('hermes_action_cancelled');
    expect(closed).toBe(true);
  } finally {
    closed = false; release.resolve(new Response('bytes', { headers: { 'content-type': 'text/plain', 'content-length': '5' } }));
    await Bun.sleep(20); fetchMock.mockRestore(); await h.cleanup(); closeStore();
  }
});

test('shutdown joins a frame after its durable commit before closing SQLite', async () => {
  const committed = deferred<void>(), release = deferred<void>();
  let store!: DeliveryStore;
  const h = await harness('sweep-committed-frame', { transport(core) {
    store = core; return new LoopbackDevTransport(devToken(core.dataDir));
  }, async afterCommit(direction) { if (direction === 'hermes') { committed.resolve(); await release.promise; } } });
  const closeStore = store.close.bind(store);
  let closed = false;
  store.close = () => { closed = true; };
  try {
    const peer = await h.connect(), root = store.binding(h.credentials.gatewayId).root_id, requestId = crypto.randomUUID();
    peer.send({ type: 'outbound', requestId, action: { op: 'send', chat_id: root, content: 'durable result', metadata: {} } });
    await committed.promise;
    const stopping = h.running.stop();
    await Bun.sleep(20); expect(closed).toBe(false);
    expect(store.count('messages', h.credentials.gatewayId)).toBe(1);
    release.resolve(); await stopping;
    expect(closed).toBe(true);
    expect(store.db.query('SELECT 1 FROM receipts WHERE binding_id=? AND scope=? AND id=?').get(h.credentials.gatewayId, 'stock', requestId)).not.toBeNull();
  } finally { release.resolve(); await h.cleanup(); closeStore(); }
});

test('startup still drains its owners if writing the failure diagnostic throws', async () => {
  const dir = mkdtempSync(join(import.meta.dir, '.sweep-log-failure-'));
  const occupied = Bun.serve({ hostname: '127.0.0.1', port: 0, fetch: () => new Response(null) });
  let transportClosed = false;
  const core = createConnectorCore({ transport: store => {
    const log = store.log.bind(store);
    store.log = (code, count) => { if (code === 'connector_start_failed') throw Error('diagnostic_write_failed'); log(code, count); };
    return { attach() {}, publish() {}, transient() {}, async close() { transportClosed = true; } };
  } });
  try {
    const outcome = await core.startConnector({ devPlaintext: true, dataDir: dir, listen: { host: '127.0.0.1', port: occupied.port! } }).then(() => null, error => error);
    expect(outcome).toBeInstanceOf(AggregateError);
    expect(outcome.errors.some((e: Error) => e.message === 'diagnostic_write_failed')).toBe(true);
    expect(transportClosed).toBe(true);
  } finally { await occupied.stop(true); rmSync(dir, { recursive: true, force: true }); }
});


test('startup repairs an open stream left on an already deleted conversation by older connectors', async () => {
  const dir = mkdtempSync(join(import.meta.dir, '.sweep-legacy-stream-'));
  const store = new DeliveryStore(dir), binding = store.createBinding('default').binding.id;
  const root = store.conversation(binding, store.binding(binding).root_id);
  const actions = new HermesActions(store, new MediaService(store), new LoopbackDevTransport('fixture-token'));
  const requestId = crypto.randomUUID(), action = { op: 'send', chat_id: root.channelId, content: 'legacy partial', metadata: { streaming: true } };
  const committed = actions.handle(binding, requestId, action);
  store.putConversation({ ...root, lifecycle: 'deleted', revision: root.revision + 1 });
  store.db.query('DELETE FROM events WHERE binding_id=?').run(binding);
  store.db.query('DELETE FROM messages WHERE binding_id=?').run(binding);
  store.close();
  const core = createConnectorCore();
  let running: Awaited<ReturnType<typeof core.startConnector>> | undefined;
  try {
    running = await core.startConnector({ devPlaintext: true, dataDir: dir, listen: { host: '127.0.0.1', port: 0 } });
    const recovered = new DeliveryStore(dir);
    try {
      expect(recovered.receipt<any>(binding, 'hermes_stream', String(committed.result.message_id), 'stream')!.value.state).toBe('deleted');
      expect(new HermesActions(recovered, new MediaService(recovered), new LoopbackDevTransport('fixture-token')).handle(binding, requestId, action).result).toEqual(committed.result);
      expect(recovered.logs(100).join()).toContain('hermes_streams_retired');
    } finally { recovered.close(); }
  } finally { await running?.stop(); rmSync(dir, { recursive: true, force: true }); }
});
