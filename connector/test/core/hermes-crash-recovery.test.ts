// SPDX-License-Identifier: MIT
import { Database } from 'bun:sqlite';
import { expect, test } from 'bun:test';
import { mkdirSync, mkdtempSync, rmSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { DeliveryStore } from '../../src/core/store';
import { Application } from '../../src/core/application';
import { HermesActions } from '../../src/core/hermes-actions';
import { MediaService } from '../../src/core/media';
import { HermesCrashRecovery } from '../../src/core/hermes-crash-recovery';
import type { NativeConnection } from '../../src/core/hermes-native-client';
import { approvalTransport } from '../helpers/approval-harness';

async function fixture(profile = 'default') {
  const scratch = resolve(import.meta.dir, '../../build/recovery'); mkdirSync(scratch, { recursive: true });
  const dir = mkdtempSync(join(scratch, 'turn-')), core = new DeliveryStore(dir);
  const binding = core.createBinding(profile).binding.id, h = await approvalTransport(core);
  const app = new Application(core, h.transport, new MediaService(core), () => {});
  h.transport.attach(app);
  const route = core.conversation(binding, core.binding(binding).root_id);
  const input: string = crypto.randomUUID();
  await h.send('actions', { type: 'send_text', channelId: route.channelId, conversationId: route.conversationId,
    clientMessageId: input, text: 'PRIVATE_CRASH_CONTENT' });
  let status = 'unknown', outcome = 'interrupted', loseReply = false, generation = 4;
  let duringResolve = () => {};
  const calls: { method: string; params: any }[] = [];
  const connection: NativeConnection = { instance: 'new-owner', profile: dir, close() {}, async rpc(method, params) {
    calls.push({ method, params });
    if (method === 'prompt.resolve_unknown') { status = 'terminal'; duringResolve(); if (loseReply) throw Error('native_rpc_unknown'); }
    if (method === 'prompt.receipt' && status === 'terminal' && loseReply) { loseReply = false; throw Error('native_rpc_unknown'); }
    return { admission_id: 'lost', status, outcome: status === 'terminal' ? outcome : null, execution_generation: generation };
  } };
  const stock = new Database(join(dir, 'state.db'));
  stock.exec('CREATE TABLE session_admissions(admission_id TEXT, target_session_id TEXT, request_id TEXT, generation INTEGER, principal_id TEXT)');
  const principal = 'messaging:' + JSON.stringify([null, 'relay', route.channelId, route.threadId, core.binding(binding).owner_id]);
  stock.query('INSERT INTO session_admissions VALUES(?,?,?,?,?)').run('lost', 'session', input, 4, principal);
  const pending = { admission_id: 'lost', input_id: input, status: 'unknown', execution_generation: 4, authority_epoch: 1 };
  const snapshot = { session_id: 'session', authority_epoch: 2, pending: [pending] };
  const actions = new HermesActions(core, new MediaService(core), h.transport);
  const recovery = new HermesCrashRecovery(core, delivery => h.transport.publish(delivery), id => actions.flushRecovery(id, d => h.transport.publish(d)));
  actions.recoveryBlocks = (id, conversation) => recovery.blocks(id, conversation);
  return { ...h, core, binding, input, route, calls, connection, snapshot, recovery, actions,
    duringResolve(run: () => void) { duringResolve = run; },
    reconcile(value: any = snapshot, current = () => true) { return recovery.reconcile(binding, route, connection, value, current); },
    state(value: string, result = 'interrupted') { status = value; outcome = result; },
    generation(value: number) { generation = value; },
    breakOwnership() { stock.exec('DROP TABLE session_admissions'); },
    foreign(principal = 'native:foreign') { stock.query('UPDATE session_admissions SET principal_id=?').run(principal); },
    async discard(authorize = () => {}) {
      const key = h.events().find(e => e.metadata.unfinished)?.metadata.unfinished;
      await recovery.discard(binding, route, connection, key, () => true, authorize);
    },
    loseReply() { loseReply = true; },
    async close() { await h.close(); stock.close(); core.close(); rmSync(dir, { recursive: true, force: true }); },
  };
}

test('crash acknowledgement is exact, durable, content-free and never resubmits the input', async () => {
  const h = await fixture();
  try {
    await h.reconcile(); await h.discard(); await h.reconcile();
    expect(h.calls).toEqual([
      { method: 'prompt.receipt', params: { session_id: 'session', admission_id: 'lost' } },
      { method: 'prompt.receipt', params: { session_id: 'session', admission_id: 'lost' } },
      { method: 'prompt.resolve_unknown', params: { session_id: 'session', admission_id: 'lost', execution_generation: 4 } },
      { method: 'prompt.receipt', params: { session_id: 'session', admission_id: 'lost' } },
    ]);
    expect(h.events().filter(e => e.metadata.interrupted)).toHaveLength(1);
    expect(h.events().at(-1)).toMatchObject({ type: 'message_edited', direction: 'app_to_hermes', messageId: h.input, content: 'PRIVATE_CRASH_CONTENT' });
    expect(h.codes()).toContain('hermes_crash_recovery_started');
    expect(h.codes()).toContain('hermes_crash_recovery_interrupted');
    expect(h.codes()).toContain('hermes_crash_recovery_resolved');
    expect(h.core.logs(1000).join()).not.toContain('PRIVATE_CRASH_CONTENT');
  } finally { await h.close(); }
});

test('lost acknowledgement reply reconciles the terminal receipt after connector restart', async () => {
  const h = await fixture();
  try {
    await h.reconcile(); h.loseReply(); await h.discard();
    expect(h.events().filter(e => e.metadata.interrupted)).toHaveLength(0);
    expect(h.codes()).toContain('hermes_crash_recovery_degraded');
    // The gateway no longer lists the terminal admission in pending. A fresh
    // recovery object must finish its saved intent from prompt.receipt alone.
    const restarted = new HermesCrashRecovery(h.core, d => h.transport.publish(d));
    await restarted.reconcile(h.binding, h.route, h.connection, { ...h.snapshot, pending: [] }, () => true);
    expect(h.calls.filter(c => c.method === 'prompt.resolve_unknown')).toHaveLength(1);
    expect(h.events().filter(e => e.metadata.interrupted)).toHaveLength(1);
  } finally { await h.close(); }
});

for (const scenario of ['missing-interface', 'unowned', 'same-owner', 'queued', 'stale-route', 'stale-generation']) test(`crash recovery safely leaves ${scenario} alone`, async () => {
  const h = await fixture();
  try {
    const snapshot = structuredClone(h.snapshot);
    if (scenario === 'missing-interface') delete (snapshot as any).pending;
    if (scenario === 'unowned') snapshot.pending[0]!.input_id = 'not-a-connector-input';
    if (scenario === 'same-owner') snapshot.pending[0]!.authority_epoch = 2;
    if (scenario === 'queued') snapshot.pending[0]!.status = 'queued';
    if (scenario === 'stale-generation') h.generation(9);
    await h.reconcile(snapshot, () => scenario !== 'stale-route');
    expect(h.calls.some(c => c.method === 'prompt.resolve_unknown')).toBe(false);
    expect(h.events().filter(e => e.metadata.interrupted)).toHaveLength(0);
    if (scenario === 'stale-generation') await expect(h.discard()).rejects.toThrow('native_recovery_request_changed');
    if (scenario === 'unowned') expect(h.codes()).toContain('hermes_crash_recovery_unowned');
    if (scenario === 'missing-interface') expect(h.codes()).toContain('hermes_crash_recovery_unsupported');
  } finally { await h.close(); }
});

test('a completed receipt settled by stock is never labelled interrupted', async () => {
  const h = await fixture();
  try {
    h.state('terminal', 'completed'); await h.reconcile();
    expect(h.calls.map(c => c.method)).toEqual(['prompt.receipt']);
    expect(h.events().filter(e => e.metadata.interrupted)).toHaveLength(0);
    expect(h.codes()).toContain('hermes_crash_recovery_resolved');
  } finally { await h.close(); }
});

test('resume publishes a decision and never acknowledges uncertainty without a tap', async () => {
  const h = await fixture();
  try {
    await h.reconcile();
    expect(h.calls.some(c => c.method === 'prompt.resolve_unknown')).toBe(false);
    expect(h.events().some(e => e.metadata.unfinished)).toBe(true);
  } finally { await h.close(); }
});

test('a foreign producer reusing a completed connector input ID is never discarded', async () => {
  const h = await fixture();
  try {
    h.foreign();
    await h.reconcile();
    expect(h.calls.some(c => c.method === 'prompt.resolve_unknown')).toBe(false);
    expect(h.events().some(e => e.metadata.interrupted || e.metadata.unfinished)).toBe(false);
  } finally { await h.close(); }
});

test('stock ASCII-escaped named profile still proves its exact producer', async () => {
  const h = await fixture('prófil');
  try {
    // Python json.dumps uses ASCII escapes even when the actual profile name
    // is Unicode. The rest of this stock principal contains only UUIDs.
    const suffix = JSON.stringify(['relay', h.route.channelId, h.route.threadId, h.core.binding(h.binding).owner_id]).slice(1);
    h.foreign('messaging:["pr\\u00f3fil",' + suffix);
    await h.reconcile();
    expect(h.events().some(e => e.metadata.unfinished)).toBe(true);
    expect(h.calls.some(c => c.method === 'prompt.resolve_unknown')).toBe(false);
  } finally { await h.close(); }
});


test('phone authorization is rechecked after receipt read immediately before discard', async () => {
  const h = await fixture();
  try {
    await h.reconcile();
    await expect(h.discard(() => { throw Error('stale_device'); })).rejects.toThrow('stale_device');
    expect(h.calls.some(c => c.method === 'prompt.resolve_unknown')).toBe(false);
  } finally { await h.close(); }
});

test('lost discard reply holds successor B until A marker commits, including durable restart', async () => {
  const h = await fixture();
  try {
    await h.reconcile();
    h.duringResolve(() => {
      const result = h.actions.handle(h.binding, crypto.randomUUID(), { op: 'send', chat_id: h.route.channelId, content: 'B answer' });
      expect(result.delivery).toBeUndefined();
      expect(h.events().some(e => e.content === 'B answer')).toBe(false);
    });
    h.loseReply(); await h.discard();
    expect(h.events().some(e => e.content === 'B answer')).toBe(false);
    const restarted = new HermesCrashRecovery(h.core, d => h.transport.publish(d), id => h.actions.flushRecovery(id, d => h.transport.publish(d)));
    await restarted.reconcile(h.binding, h.route, h.connection, { ...h.snapshot, pending: [] }, () => true);
    expect(h.events().slice(-2).map(e => e.metadata.interrupted ? 'A interrupted' : e.content)).toEqual(['A interrupted', 'B answer']);
    expect(h.codes()).toContain('hermes_crash_recovery_output_held');
    expect(h.codes()).toContain('hermes_crash_recovery_output_released');
    expect(h.calls.filter(c => c.method === 'prompt.resolve_unknown')).toHaveLength(1);
  } finally { await h.close(); }
});


test('unreadable producer evidence fails closed with diagnostic evidence', async () => {
  const h = await fixture();
  try {
    h.breakOwnership(); await h.reconcile();
    expect(h.events().some(e => e.metadata.unfinished || e.metadata.interrupted)).toBe(false);
    expect(h.calls).toHaveLength(0);
    expect(h.codes()).toContain('hermes_crash_recovery_ownership_degraded');
  } finally { await h.close(); }
});
