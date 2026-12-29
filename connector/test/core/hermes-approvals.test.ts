// SPDX-License-Identifier: MIT
import { test, expect, spyOn } from 'bun:test';
import { Database } from 'bun:sqlite';
import { mkdirSync, mkdtempSync, rmSync } from 'node:fs';
import { resolve, join } from 'node:path';
import { DeliveryStore } from '../../src/core/store';
import { HermesActions } from '../../src/core/hermes-actions';
import { HermesApprovals } from '../../src/core/hermes-approvals';
import { Application } from '../../src/core/application';
import { MediaService } from '../../src/core/media';
import { capabilities } from './helpers';
import { approvalTransport } from '../helpers/approval-harness';
import type { NativeEvent, NativeConnection } from '../../src/core/hermes-native-client';
import type { ApprovalCard, NativeApproval } from '../../src/core/hermes-approval-cards';

async function fixture(attachFailure = false, mapped = false, now?: () => number) {
  const scratch = resolve(import.meta.dir, '../../build/approval'); mkdirSync(scratch, { recursive: true });
  const dir = mkdtempSync(join(scratch, 'cards-')), core = new DeliveryStore(dir);
  const binding = core.createBinding('default').binding.id;
  const h = await approvalTransport(core), media = new MediaService(core), calls: { method: string; params: any }[] = [];
  let status = 'resolved', generation = 4, fail = false;
  let snapshotPrompts: NativeApproval[] = [];
  const sessions = new Map<string, NativeApproval[]>();
  let feed: (event: NativeEvent) => void = () => {};
  let disconnected = () => {};
  let snapshotFailure = false;
  let beforeReply: (() => void) | undefined;
  let beforeSnapshot: (() => void) | undefined;
  const connection: NativeConnection = { profile: dir, instance: 'instance', close() { disconnected(); }, async rpc(method, params) {
    calls.push({ method, params });
    if (method === 'session.resume' && snapshotFailure) throw Error('native_snapshot_invalid');
    if (method === 'session.resume') { beforeSnapshot?.(); return { session_id: params!.session_id, execution_generation: generation, prompts: sessions.get(String(params!.session_id)) ?? snapshotPrompts }; }
    if (fail) throw Error('native_rpc_unknown');
    if (status === 'stale_generation') throw Error('stale_generation');
    beforeReply?.();
    return { status, prompt_id: params!.prompt_id };
  } };
  const hermes = new HermesActions(core, media, h.transport);
  const approvals = new HermesApprovals(core, h.transport, hermes, d => h.transport.publish(d), { profileHomes: { default: dir } }, async (_home, onEvent, onClose) => { if (attachFailure) throw Error('synthetic_attach_failure'); feed = onEvent; disconnected = onClose; return connection; }, undefined, now);
  const app = new Application(core, h.transport, media, () => {});
  app.hermesApprovals = approvals; h.transport.attach(app); h.scope();
  const route = core.conversation(binding, core.binding(binding).root_id);
  const mappingDb = mapped ? installMapping({ connection, core, binding, route }) : undefined;
  const prompt: NativeApproval = { kind: 'approval', prompt_id: 'exact-A', execution_generation: generation, command: 'REDACTED_COMMAND_SENTINEL', description: 'DESCRIPTION_SENTINEL', choices: ['once', 'deny', 'session', 'always'] };
  const publish = (p = prompt) => approvals.cards.publish(binding, route, connection, 'session', p);
  const answer = (card: ApprovalCard, optionId = 'once', version = card.version, answerId = crypto.randomUUID()) => h.send('actions', {
    type: 'answer_prompt', channelId: route.channelId, conversationId: route.conversationId,
    promptMessageId: card.messageId, promptId: card.promptId, optionId, answerId, promptVersion: version,
  });
  const dispatch = async () => { const row = core.firstQueued(binding); if (row) await approvals.dispatch(app, binding, row); };
  return { ...h, core, approvals, app, route, prompt, calls, connection, publish, answer, dispatch,
    feed() { return feed; },
    failSnapshot() { snapshotFailure = true; },
    beforeReply(callback: () => void) { beforeReply = callback; },
    beforeSnapshot(callback: () => void) { beforeSnapshot = callback; },
    snapshots(prompts: NativeApproval[]) { snapshotPrompts = prompts; },
    sessionSnapshot(session: string, prompts: NativeApproval[]) { sessions.set(session, prompts); },
    result(value: string) { status = value; }, lost() { fail = true; }, generation(value: number) { generation = value; },
    async close() { await approvals.close(); mappingDb?.close(); await h.close(); core.close(); rmSync(dir, { recursive: true, force: true }); },
  };
}

test('native publication preserves the reviewed tuple and exact body, while competing answers share one CAS', async () => {
  const h = await fixture(false, true);
  try {
    const card = h.publish(), event = h.events().at(-1);
    expect(event.content).toBe(h.prompt.command + '\n\n' + h.prompt.description);
    expect(event.metadata.prompt).toMatchObject({ kind: 'approval', options: [{ id: 'once', label: 'Allow Once', style: 'primary' }, { id: 'session', label: 'Allow Session' }, { id: 'always', label: 'Always Allow' }, { id: 'deny', label: 'Deny', style: 'danger' }], promptVersion: card.version });
    const reviewed = h.encrypted.get<any>(h.binding, 'prompt', card.promptId);
    expect(reviewed.review.action).toEqual({ method: 'approval.respond', ...card.target, command: h.prompt.command, description: h.prompt.description, choices: h.prompt.choices });
    expect(h.publish()).toEqual(card); expect(h.events()).toHaveLength(1);
    expect((await h.answer(card, 'once', '00'.repeat(32))).operation).toBe('error');
    expect((await h.answer(card, 'unknown')).operation).toBe('error');
    const answerId = crypto.randomUUID();
    expect((await h.answer(card, 'once', card.version, answerId)).operation).toBe('actions_result');
    expect((await h.answer(card, 'deny')).operation).toBe('error');
    expect((await h.answer(card, 'once', card.version, answerId)).operation).toBe('actions_result');
    const queued = h.core.firstQueued(h.binding)!;
    expect(JSON.parse(queued.frame)).toMatchObject({ type: 'hermes_native_approval', target: card.target });
    expect(queued.frame).not.toContain('prompt_response');
    await h.dispatch();
    expect(h.calls.filter(c => c.method === 'approval.respond')).toEqual([{ method: 'approval.respond', params: { session_id: 'session', execution_generation: 4, prompt_id: 'exact-A', choice: 'once' } }]);
    expect(h.events().at(-1).metadata.prompt.state).toBe('acknowledged');
    expect(h.codes()).toContain('hermes_approval_answer_resolved');
    expect(h.core.logs(1000).join()).not.toMatch(/REDACTED_COMMAND_SENTINEL|DESCRIPTION_SENTINEL/);
    expect(h.core.firstQueued(h.binding)).toBeNull();
  } finally { await h.close(); }
});

for (const [status, state, code] of [
  ['resolved', 'acknowledged', 'resolved'], ['already_resolved', 'response_window_closed', 'already_resolved'],
  ['stale_generation', 'outdated', 'stale'], ['lost', 'outcome_unknown', 'unknown'],
]) test(`native ${status} maps to ${state} without replacing the request`, async () => {
  const h = await fixture(false, true);
  try {
    const card = h.publish(); h.generation(900);
    if (status === 'lost') h.lost(); else h.result(status!);
    await h.answer(card, 'deny'); await h.dispatch();
    expect(h.events().at(-1).metadata.prompt.state).toBe(state);
    expect(h.calls.find(c => c.method === 'approval.respond')!.params).toEqual({ session_id: 'session', execution_generation: 4, prompt_id: 'exact-A', choice: 'deny' });
    expect(h.codes()).toContain('hermes_approval_answer_' + code);
    expect(h.core.firstQueued(h.binding)).toBeNull();
    const b = h.publish({ ...h.prompt, prompt_id: 'exact-B', execution_generation: 900 });
    expect((await h.answer(card)).operation).toBe('error');
    expect(h.approvals.cards.get(h.binding, b.promptId)!.state).toBe('open');
  } finally { await h.close(); }
});

test('snapshots settle missing requests and old instances; replay never reopens them', async () => {
  const h = await fixture();
  try {
    const a = h.publish(), b = h.publish({ ...h.prompt, prompt_id: 'exact-B' });
    h.approvals.cards.reconcile(h.binding, h.route, h.connection, 'session', 4, [{ ...h.prompt, prompt_id: 'exact-B' }]);
    expect(h.approvals.cards.get(h.binding, a.promptId)!.state).toBe('response_window_closed');
    expect(h.approvals.cards.get(h.binding, b.promptId)!.state).toBe('open');
    expect(h.publish().state).toBe('response_window_closed');
    h.approvals.cards.reconcile(h.binding, h.route, { ...h.connection, instance: 'restarted' }, 'session', 4, []);
    expect(h.approvals.cards.get(h.binding, b.promptId)!.state).toBe('outdated');
    expect(h.codes()).toContain('hermes_approval_settled');
  } finally { await h.close(); }
});

test('lost replies are never resent after queue replay, and snapshot disappearance closes unknown', async () => {
  const h = await fixture(false, true);
  try {
    const card = h.publish(); await h.answer(card); const row = h.core.firstQueued(h.binding)!;
    h.lost(); await h.dispatch();
    await h.approvals.dispatch(h.app, h.binding, row);
    expect(h.calls.filter(c => c.method === 'approval.respond')).toHaveLength(1);
    h.approvals.cards.reconcile(h.binding, h.route, h.connection, 'session', 4, []);
    expect(h.events().at(-1).metadata.prompt.state).toBe('response_window_closed');
    await h.approvals.dispatch(h.app, h.binding, row);
    expect(h.events().at(-1).metadata.prompt.state).toBe('response_window_closed');
    expect(h.codes()).toContain('hermes_approval_answer_unknown');
  } finally { await h.close(); }
});

test('stock relay approval projection is text and historical stock card answers never enter the relay queue', async () => {
  const h = await fixture();
  try {
    const { HermesActions } = await import('../../src/core/hermes-actions');
    const hermes = new HermesActions(h.core, new MediaService(h.core), h.transport);
    const result = hermes.handle(h.binding, 'stock-id', { op: 'prompt', chat_id: h.route.channelId,
      prompt_id: 'abcdef.12345678', prompt_kind: 'approval', content: 'STOCK_CONTENT_SENTINEL',
      options: [{ id: 'once', label: 'Allow Once', style: 'primary' }, { id: 'deny', label: 'Deny', style: 'danger' }] });
    expect(result.delivery!.event.metadata.contentKind).toBe('text');
    // A previous connector version may have stored an answerable-looking raw
    // stock card. Even the development API must refuse its FIFO answer path.
    const event = result.delivery!.event;
    h.core.addEvent({ ...event, eventId: crypto.randomUUID(), sequence: h.core.next(h.binding, 'feed'), type: 'message_edited',
      metadata: { version: 2, contentKind: 'prompt', textFormat: 'plain', prompt: { version: 1, body: event.content, promptId: 'abcdef.12345678', kind: 'approval',
        options: [{ id: 'once', label: 'Allow Once', style: 'primary' }, { id: 'deny', label: 'Deny', style: 'danger' }], state: 'open', ownerEvidence: 'matching', selectedOptionId: null } } });
    const scope = { ...h.scope(), protocolVersion: 3 as const, accept: capabilities.join(',') };
    await expect(h.app.submit(h.binding, scope, { type: 'answer_prompt', channelId: h.route.channelId, conversationId: h.route.conversationId,
      answerId: crypto.randomUUID(), promptMessageId: event.messageId, promptId: 'abcdef.12345678', optionId: 'once' })).rejects.toThrow('prompt_outdated');
    expect(h.core.firstQueued(h.binding)).toBeNull();
    expect(h.calls).toEqual([]);
    expect(h.codes()).toContain('hermes_approval_stock_answer_blocked');
    expect(h.core.logs(1000).join()).not.toContain('STOCK_CONTENT_SENTINEL');
  } finally { await h.close(); }
});

function installMapping(h: { connection: NativeConnection; core: DeliveryStore; binding: string; route: ReturnType<DeliveryStore['conversation']> }) {
  const db = new Database(join(h.connection.profile, 'state.db'));
  db.exec('CREATE TABLE sessions(id TEXT,source TEXT,chat_id TEXT,thread_id TEXT,parent_session_id TEXT,end_reason TEXT,model_config TEXT); CREATE TABLE gateway_routing(scope TEXT,session_key TEXT,entry_json TEXT)');
  db.query('INSERT INTO sessions(id,source,chat_id,thread_id) VALUES(?,?,?,NULL)').run('session', 'relay', h.route.channelId);
  const key = `agent:main:relay:group:${h.route.channelId}`;
  db.query('INSERT INTO gateway_routing VALUES(?,?,?)').run('', key, JSON.stringify({ session_id: 'session', platform: 'relay', session_key: key,
    origin: { platform: 'relay', chat_id: h.route.channelId, user_id: h.core.binding(h.binding).owner_id, thread_id: null } }));
  return db;
}
async function until(read: () => boolean) {
  const end = performance.now() + 4000;
  while (!read()) { if (performance.now() > end) throw Error('approval_test_timeout'); await Bun.sleep(10); }
}

for (const native of [true, false]) test(`stock projection ${native ? 'is suppressed by a native card' : 'falls back to text when no native request appears'}`, async () => {
  const h = await fixture(), db = installMapping(h);
  try {
    const action = { op: 'prompt', chat_id: h.route.channelId, prompt_id: 'abcdef.12345678', prompt_kind: 'approval', content: 'STOCK_ONLY_SENTINEL',
      options: [{ id: 'once', label: 'Allow Once', style: 'primary' }, { id: 'deny', label: 'Deny', style: 'danger' }] };
    const result = await h.approvals.stock(h.binding, 'stock-message', action);
    expect(result.success).toBe(true);
    expect(h.events()).toHaveLength(0);
    if (native) h.snapshots([h.prompt]);
    h.approvals.sync();
    await until(() => h.codes().includes(native ? 'hermes_approval_stock_suppressed' : 'hermes_approval_native_unavailable'));
    expect(h.events().filter(e => e.type === 'message_created')).toHaveLength(1);
    expect(h.events().at(-1).metadata.contentKind).toBe(native ? 'prompt' : 'text');
    expect(h.events().at(-1).content).toBe(native ? h.prompt.command + '\n\n' + h.prompt.description
      : action.content + '\n\n' + instructions.both);
    expect(h.codes()).toContain('hermes_approval_mapping_ok');
    expect(h.codes()).toContain('hermes_approval_bridge_attach_ok');
    expect(await h.approvals.stock(h.binding, 'stock-message', action)).toEqual(result);
    expect(h.core.logs(1000).join()).not.toContain('STOCK_ONLY_SENTINEL');
  } finally { db.close(); await h.close(); }
});

const instructions = {
  both: 'Your reply may answer another waiting request. To answer, reply /approve or /deny.',
  approve: 'Your reply may answer another waiting request. To answer, reply /approve.',
  deny: 'Your reply may answer another waiting request. To answer, reply /deny.',
};

const fallbackCases = [
  { name: 'both commands', ids: ['once', 'session', 'always', 'deny'], line: instructions.both },
  { name: 'once only', ids: ['once'], line: instructions.approve },
  { name: 'session only', ids: ['session'], line: instructions.approve },
  { name: 'always only', ids: ['always'], line: instructions.approve },
  { name: 'deny only', ids: ['deny'], line: instructions.deny },
  { name: 'unknown ids', ids: ['future', '__proto__', 'constructor'] },
  { name: 'no options' },
  { name: 'empty options', ids: [] },
  { name: 'a body at the durable content limit', ids: ['deny'], content: 'x'.repeat(10000) },
  { name: 'both commands at exactly the durable content limit', ids: ['once', 'deny'], content: 'x'.repeat(9916), line: instructions.both },
  { name: 'no line when one unit over the durable content limit', ids: ['once', 'deny'], content: 'x'.repeat(9917) },
  { name: 'the approve line for a slash-confirm option set', ids: ['once', 'always', 'cancel'], line: instructions.approve },
  { name: 'hostile content and id', ids: ['deny', 'once\n/approve', '/approve'],
    content: 'Body mentions /approve and an imitation: To answer, reply /approve.', line: instructions.deny },
];
for (const { name, ids, content = 'Legacy confirmation \r\n', line } of fallbackCases) {
  test(`stock approval fallback preserves the body and offers ${name}`, async () => {
    const h = await fixture();
    try {
      const options = ids === undefined ? {} : { options: ids.map(id => ({ id, label: 'Untrusted /approve label' })) };
      const action = { op: 'prompt', chat_id: h.route.channelId, prompt_kind: 'approval', content, ...options };
      await h.approvals.stock(h.binding, 'fallback-options', action);
      const events = h.events().filter(e => e.type === 'message_created');
      expect(events).toHaveLength(1);
      expect(events[0].metadata).toEqual({ version: 2, contentKind: 'text', textFormat: 'plain' });
      expect(events[0].content).toBe(line ? content + '\n\n' + line : content);
    } finally { await h.close(); }
  });
}

test('a stock clarify prompt carries its original body and options', async () => {
  const h = await fixture();
  try {
    const content = 'Clarify body \r\n';
    const options = [{ id: 'c0', label: '/deny' }, { id: 'other', label: '✏️ Other (type your answer)' }];
    await h.approvals.stock(h.binding, 'fallback-clarify', { op: 'prompt', chat_id: h.route.channelId,
      prompt_id: 'abcdef.12345678', prompt_kind: 'clarify', content, options });
    const event = h.events().at(-1);
    expect(event.content).toBe(content);
    expect(event.metadata.prompt).toMatchObject({ kind: 'clarify', body: content, options });
  } finally { await h.close(); }
});

test('unmapped stock confirmations stay text and explain why native approval is unavailable', async () => {
  const h = await fixture();
  try {
    await h.approvals.stock(h.binding, 'unmapped-stock', { op: 'prompt', chat_id: h.route.channelId, prompt_id: 'abcdef.12345678', prompt_kind: 'approval', content: 'Legacy confirmation' });
    expect(h.events().at(-1).metadata.contentKind).toBe('text');
    expect(h.codes()).toContain('hermes_approval_native_unavailable');
    expect(h.codes()).toContain('hermes_approval_unavailable_mapping');
    expect(h.calls).toEqual([]);
  } finally { await h.close(); }
});

test('dispatch refuses unoffered session/always and a substituted tuple even after E2E admission', async () => {
  const h = await fixture();
  try {
    const card = h.publish({ ...h.prompt, choices: ['once', 'deny'] }); await h.answer(card); const row = h.core.firstQueued(h.binding)!;
    for (const choice of ['session', 'always']) {
      const frame = JSON.parse(row.frame); frame.action.optionId = choice;
      await expect(h.approvals.dispatch(h.app, h.binding, { ...row, frame: JSON.stringify(frame) })).rejects.toThrow('prompt_outdated');
    }
    const frame = JSON.parse(row.frame); frame.target.prompt_id = 'replacement';
    await expect(h.approvals.dispatch(h.app, h.binding, { ...row, frame: JSON.stringify(frame) })).rejects.toThrow('prompt_outdated');
    expect(h.calls).toEqual([]);
    expect(h.codes().filter(c => c === 'hermes_approval_answer_blocked')).toHaveLength(3);
  } finally { await h.close(); }
});

test('bridge attach failure retains text with content-free stage diagnostics', async () => {
  const h = await fixture(true), db = installMapping(h);
  try {
    await h.approvals.stock(h.binding, 'attach-failed', { op: 'prompt', chat_id: h.route.channelId, prompt_kind: 'approval', content: 'PRIVATE_ATTACH_SENTINEL' });
    expect(h.events().at(-1).metadata.contentKind).toBe('text');
    expect(h.codes()).toContain('hermes_approval_bridge_attach_failed');
    expect(h.codes()).toContain('hermes_approval_native_unavailable');
    expect(h.codes()).toContain('hermes_approval_unavailable_attach');
    expect(h.core.logs(1000).join()).not.toContain('PRIVATE_ATTACH_SENTINEL');
  } finally { db.close(); await h.close(); }
});

test('reattachment reuses the reviewed card; retired socket events cannot acquire a new instance identity', async () => {
  const h = await fixture(), db = installMapping(h);
  try {
    h.snapshots([h.prompt]);
    const stock = { op: 'prompt', chat_id: h.route.channelId, prompt_kind: 'approval', content: 'Stock request' };
    await h.approvals.stock(h.binding, 'stock-before-reconnect', stock);
    const original = h.approvals.cards.cards(h.binding)[0]!, retired = h.feed();
    h.connection.close(); h.approvals.sync();
    await until(() => h.codes().filter(c => c === 'hermes_approval_bridge_attach_ok').length === 2);
    expect(h.approvals.cards.get(h.binding, original.promptId)!.version).toBe(original.version);
    expect(h.events().filter(e => e.type === 'message_created')).toHaveLength(1);
    retired({ type: 'approval.request', session_id: 'session', payload: { ...h.prompt, prompt_id: 'late-old-socket' } });
    expect(h.approvals.cards.cards(h.binding)).toHaveLength(1);
    h.connection.instance = 'new-instance'; h.snapshots([]); h.connection.close(); h.approvals.sync();
    await until(() => h.approvals.cards.get(h.binding, original.promptId)!.state === 'outdated');
    expect(h.codes()).toContain('hermes_approval_bridge_detached');
  } finally { db.close(); await h.close(); }
});

test('malformed native events and failed snapshots preserve diagnostic evidence without content', async () => {
  const h = await fixture(), db = installMapping(h);
  try {
    await h.approvals.stock(h.binding, 'event-errors', { op: 'prompt', chat_id: h.route.channelId, prompt_kind: 'approval', content: 'Stock request' });
    h.feed()({ type: 'approval.request', session_id: 'session', payload: { ...h.prompt, command: 'PRIVATE_OVERSIZE_SENTINEL'.repeat(300) } });
    expect(h.approvals.cards.cards(h.binding)).toHaveLength(0);
    expect(h.codes()).toContain('hermes_approval_event_failed');
    h.failSnapshot(); h.approvals.sync();
    await until(() => h.codes().includes('hermes_approval_snapshot_failed'));
    expect(h.codes()).toContain('hermes_approval_native_unavailable');
    expect(h.core.logs(1000).join()).not.toContain('PRIVATE_OVERSIZE_SENTINEL');
  } finally { db.close(); await h.close(); }
});

test('a changed native display under an existing tuple invalidates its reviewed version', async () => {
  const h = await fixture();
  try {
    const card = h.publish();
    expect(() => h.publish({ ...h.prompt, command: 'DIFFERENT_PRIVATE_COMMAND' })).toThrow('native_request_changed');
    expect(h.approvals.cards.get(h.binding, card.promptId)!.state).toBe('outdated');
    expect((await h.answer(card)).operation).toBe('error');
    expect(h.codes()).toContain('hermes_approval_request_changed');
    expect(h.core.logs(1000).join()).not.toContain('DIFFERENT_PRIVATE_COMMAND');
  } finally { await h.close(); }
});

test('a queued answer cannot dispatch after its card was authoritatively settled', async () => {
  const h = await fixture(), db = installMapping(h);
  try {
    const card = h.publish(); await h.answer(card);
    h.approvals.cards.reconcile(h.binding, h.route, h.connection, 'session', 4, []);
    await h.dispatch();
    expect(h.calls.filter(c => c.method === 'approval.respond')).toEqual([]);
    expect(h.approvals.cards.get(h.binding, card.promptId)!.state).toBe('response_window_closed');
    expect(h.core.firstQueued(h.binding)).toBeNull();
    expect(h.codes()).toContain('hermes_approval_answer_already_resolved');
  } finally { db.close(); await h.close(); }
});

test('a missing route invalidates its card and fences an already queued answer', async () => {
  const h = await fixture(), db = installMapping(h);
  try {
    h.snapshots([h.prompt]);
    await h.approvals.stock(h.binding, 'mapped-card', { op: 'prompt', chat_id: h.route.channelId, prompt_kind: 'approval', content: 'Stock request' });
    const card = h.approvals.cards.cards(h.binding)[0]!;
    await h.answer(card);
    db.exec('DELETE FROM gateway_routing');
    h.approvals.sync();
    await Bun.sleep(100);
    expect(h.approvals.cards.get(h.binding, card.promptId)!.state).toBe('outdated');
    await h.dispatch();
    expect(h.calls.filter(c => c.method === 'approval.respond')).toEqual([]);
    expect(h.core.firstQueued(h.binding)).toBeNull();
    expect(h.codes()).toContain('hermes_approval_mapping_missing');
    expect(h.codes()).toContain('hermes_approval_answer_stale');
  } finally { db.close(); await h.close(); }
});

test('routing read errors retain subscriptions and cards until reconciliation can read again', async () => {
  let now = 100000;
  const h = await fixture(false, true, () => now), db = new Database(join(h.connection.profile, 'state.db'));
  try {
    h.snapshots([h.prompt]);
    await h.approvals.stock(h.binding, 'mapped-card', { op: 'prompt', chat_id: h.route.channelId, prompt_kind: 'approval', content: 'Stock request' });
    const card = h.approvals.cards.cards(h.binding)[0]!;
    const resumes = h.calls.length;
    db.exec('BEGIN EXCLUSIVE'); h.approvals.sync();
    await until(() => h.codes().includes('hermes_approval_mapping_read_failed'));
    db.exec('ROLLBACK');
    expect(h.approvals.cards.get(h.binding, card.promptId)!.state).toBe('open');
    expect(h.codes()).not.toContain('hermes_approval_bridge_detached');
    now += 4999;
    h.approvals.sync(); await Promise.resolve();
    expect(h.calls).toHaveLength(resumes);
    h.snapshots([]);
    now += 1; h.approvals.sync();
    await until(() => h.approvals.cards.get(h.binding, card.promptId)!.state === 'response_window_closed');
    expect(h.codes()).toContain('hermes_approval_mapping_ok');
    expect(h.codes()).toContain('hermes_approval_settled');
  } finally { db.close(); await h.close(); }
}, 10000);

test('an event routing read error preserves the card without restoring quarantined stock text', async () => {
  const h = await fixture(false, true), db = new Database(join(h.connection.profile, 'state.db'));
  try {
    await h.approvals.stock(h.binding, 'suppressed-stock', { op: 'prompt', chat_id: h.route.channelId, prompt_kind: 'approval', content: 'Stock confirmation' });
    h.snapshots([h.prompt]); h.approvals.sync();
    await until(() => h.codes().includes('hermes_approval_stock_suppressed'));
    const card = h.approvals.cards.cards(h.binding)[0]!;
    db.exec('BEGIN EXCLUSIVE');
    h.feed()({ type: 'approval.settled', session_id: 'session', payload: { prompt_id: h.prompt.prompt_id, execution_generation: 4 } });
    db.exec('ROLLBACK');
    expect(h.codes()).toContain('hermes_approval_mapping_read_failed');
    expect(h.approvals.cards.get(h.binding, card.promptId)!.state).toBe('open');
    expect(h.events().filter(e => e.metadata.contentKind === 'text')).toEqual([]);
    expect(h.codes()).not.toContain('hermes_approval_native_unavailable');
  } finally { db.close(); await h.close(); }
});

test('an unavailable routing read retains the queued answer and retries after backoff', async () => {
  let now = 100000;
  const h = await fixture(false, true, () => now), db = new Database(join(h.connection.profile, 'state.db'));
  try {
    const card = h.publish(); h.snapshots([h.prompt]); await h.answer(card);
    const row = h.core.firstQueued(h.binding)!;
    const identity = h.encrypted.get<any>(h.binding, 'dispatch', row.buffer_id)!;
    const state = h.approvals.cards.get(h.binding, card.promptId)!.state;
    db.exec('BEGIN EXCLUSIVE');
    await expect(h.dispatch()).rejects.toThrow('hermes_approval_mapping_read_failed');
    db.exec('ROLLBACK');
    expect(h.approvals.cards.get(h.binding, card.promptId)!.state).toBe(state);
    expect(h.ledger.state(identity)).toBe('accepted');
    expect(h.core.firstQueued(h.binding)!.buffer_id).toBe(row.buffer_id);
    expect(h.calls).toEqual([]);
    expect(h.codes()).toContain('hermes_approval_mapping_read_failed');
    now += 4999;
    await expect(h.dispatch()).rejects.toThrow('native_backoff');
    h.approvals.sync(); await Promise.resolve();
    expect(h.calls).toEqual([]);
    now += 1;
    await h.dispatch();
    expect(h.calls.filter(c => c.method === 'approval.respond')).toHaveLength(1);
    expect(h.approvals.cards.get(h.binding, card.promptId)!.state).toBe('acknowledged');
    expect(h.core.firstQueued(h.binding)).toBeNull();
    expect(h.codes()).toContain('hermes_approval_mapping_ok');
    expect(h.codes()).toContain('hermes_approval_answer_resolved');
  } finally { db.close(); await h.close(); }
}, 10000);

for (const boundary of ['witness', 'resume']) test(`an unavailable routing read after ${boundary} blocks the native write without declaring the card outdated`, async () => {
  const h = await fixture(false, true), db = new Database(join(h.connection.profile, 'state.db'));
  try {
    const card = h.publish(); await h.answer(card);
    if (boundary === 'resume') h.beforeSnapshot(() => db.exec('BEGIN EXCLUSIVE'));
    else {
      const begin = h.ledger.beginDispatch.bind(h.ledger);
      h.ledger.beginDispatch = async identity => {
        const allowed = await begin(identity);
        db.exec('BEGIN EXCLUSIVE');
        return allowed;
      };
    }
    await h.dispatch();
    db.exec('ROLLBACK');
    expect(h.calls.filter(c => c.method === 'approval.respond')).toEqual([]);
    // The witnessed tombstone already exists: preserve the existing unknown
    // outcome fence instead of making this decision eligible for replay.
    expect(h.approvals.cards.get(h.binding, card.promptId)!.state).toBe('outcome_unknown');
    expect(h.core.firstQueued(h.binding)).toBeNull();
    expect(h.codes()).toContain('hermes_approval_mapping_read_failed');
    expect(h.codes()).toContain('hermes_approval_answer_unknown');
    expect(h.codes()).not.toContain('hermes_approval_answer_stale');
    expect(h.codes()).not.toContain('hermes_approval_answer_dispatched');
  } finally { db.close(); await h.close(); }
});

test('settlement arriving before a resolved RPC reply preserves the confirmed choice', async () => {
  const h = await fixture(), db = installMapping(h);
  try {
    const card = h.publish(); await h.answer(card, 'deny');
    h.beforeReply(() => h.approvals.cards.settle(h.binding, card, 'response_window_closed'));
    await h.dispatch();
    expect(h.events().at(-1).metadata.prompt).toMatchObject({ state: 'acknowledged', selectedOptionId: 'deny' });
  } finally { db.close(); await h.close(); }
});

for (const change of ['missing', 'reset']) test(`dispatch rechecks a ${change} routing entry before the next poll`, async () => {
  const h = await fixture(false, true), db = new Database(join(h.connection.profile, 'state.db'));
  try {
    const card = h.publish(); await h.answer(card);
    if (change === 'missing') db.exec('DELETE FROM gateway_routing');
    else db.exec(`UPDATE sessions SET id='replacement'; UPDATE gateway_routing SET entry_json=json_set(entry_json,'$.session_id','replacement')`);
    await h.dispatch();
    expect(h.calls).toEqual([]);
    expect(h.approvals.cards.get(h.binding, card.promptId)!.state).toBe('outdated');
    expect(h.core.firstQueued(h.binding)).toBeNull();
    expect(h.codes()).toContain('hermes_approval_answer_stale');
  } finally { db.close(); await h.close(); }
});

test('recreating the bridge retains the dispatch fence and reconciles an unknown saved card', async () => {
  const h = await fixture(false, true);
  let recovered: HermesApprovals | undefined;
  try {
    const card = h.publish(); await h.answer(card); const row = h.core.firstQueued(h.binding)!;
    h.lost(); await h.dispatch(); await h.approvals.close();
    recovered = new HermesApprovals(h.core, h.transport, new HermesActions(h.core, new MediaService(h.core), h.transport),
      d => h.transport.publish(d), { profileHomes: { default: h.connection.profile } }, async () => { throw Error('must_not_redial_for_replay'); });
    expect(recovered.cards.get(h.binding, card.promptId)!.state).toBe('outcome_unknown');
    await recovered.dispatch(h.app, h.binding, row);
    expect(h.calls.filter(c => c.method === 'approval.respond')).toHaveLength(1);
    recovered.cards.reconcile(h.binding, h.route, h.connection, 'session', 4, []);
    expect(h.events().at(-1).metadata.prompt.state).toBe('response_window_closed');
    expect(h.codes()).toContain('hermes_approval_answer_unknown');
  } finally { await recovered?.close(); await h.close(); }
});

test('one native card cannot hide two stock confirmations in the same generation', async () => {
  const h = await fixture(), db = installMapping(h);
  try {
    const action = { op: 'prompt', chat_id: h.route.channelId, prompt_kind: 'approval', content: 'Stock request' };
    await h.approvals.stock(h.binding, 'stock-first', { ...action, prompt_id: 'abcdef.11111111' });
    await h.approvals.stock(h.binding, 'stock-second', { ...action, prompt_id: 'abcdef.22222222' });
    h.snapshots([h.prompt]); h.approvals.sync();
    await until(() => h.events().filter(e => e.metadata.contentKind === 'text').length === 2 || h.codes().includes('hermes_approval_stock_suppressed'));
    expect(h.codes()).not.toContain('hermes_approval_stock_suppressed');
    expect(h.events().filter(e => e.metadata.contentKind === 'text')).toHaveLength(2);
    expect(h.codes()).toContain('hermes_approval_native_unavailable');
  } finally { db.close(); await h.close(); }
});

test('settlement during witness verification survives the dispatch tombstone write', async () => {
  const h = await fixture(false, true);
  try {
    const card = h.publish(); await h.answer(card);
    const begin = h.ledger.beginDispatch.bind(h.ledger);
    h.ledger.beginDispatch = async identity => {
      const allowed = await begin(identity);
      h.approvals.cards.settle(h.binding, card, 'response_window_closed');
      return allowed;
    };
    await h.dispatch();
    expect(h.calls.filter(c => c.method === 'approval.respond')).toEqual([]);
    expect(h.approvals.cards.get(h.binding, card.promptId)!.state).toBe('response_window_closed');
    expect(h.codes()).toContain('hermes_approval_answer_already_resolved');
  } finally { await h.close(); }
});

for (const change of ['settled', 'reset']) test(`a ${change} request during resume is rechecked before the native write`, async () => {
  const h = await fixture(false, true), db = new Database(join(h.connection.profile, 'state.db'));
  try {
    const card = h.publish(); await h.answer(card);
    h.beforeSnapshot(() => {
      if (change === 'settled') h.approvals.cards.settle(h.binding, card, 'response_window_closed');
      else db.exec('DELETE FROM gateway_routing');
    });
    await h.dispatch();
    expect(h.calls.filter(c => c.method === 'approval.respond')).toEqual([]);
    expect(h.approvals.cards.get(h.binding, card.promptId)!.state).toBe(change === 'settled' ? 'response_window_closed' : 'outdated');
    expect(h.codes()).toContain(change === 'settled' ? 'hermes_approval_answer_already_resolved' : 'hermes_approval_answer_stale');
  } finally { db.close(); await h.close(); }
});

for (const choice of ['once', 'session', 'always', 'deny']) test(`stock choice ${choice} answers only its immutable native target`, async () => {
  const h = await fixture(false, true);
  try {
    const a = h.publish(), b = h.publish({ ...h.prompt, prompt_id: 'exact-B' });
    expect((await h.answer(b, choice)).operation).toBe('actions_result');
    await h.dispatch();
    expect(h.calls.filter(c => c.method === 'approval.respond')).toEqual([{ method: 'approval.respond', params: {
      session_id: 'session', execution_generation: 4, prompt_id: 'exact-B', choice,
    } }]);
    expect(h.approvals.cards.get(h.binding, a.promptId)!.state).toBe('open');
    expect(h.events().at(-1).metadata.prompt).toMatchObject({ state: 'acknowledged', selectedOptionId: choice });
  } finally { await h.close(); }
});

test('native choices fail closed on unknown, duplicated or missing stock decisions', async () => {
  const h = await fixture();
  try {
    for (const choices of [['once', 'deny', 'unknown'], ['once', 'deny', 'once'], ['session', 'deny'], ['once']]) {
      expect(() => h.publish({ ...h.prompt, choices })).toThrow('native_approval_invalid');
    }
    expect(h.events()).toEqual([]);
    const card = h.publish({ ...h.prompt, choices: ['once', 'always', 'deny'] });
    expect(h.events().at(-1).metadata.prompt.options.map((o: any) => o.id)).toEqual(['once', 'always', 'deny']);
    expect((await h.answer(card, 'session')).operation).toBe('error');
  } finally { await h.close(); }
});

test('stock translated labels survive native publication without enlarging the native choice set', async () => {
  const h = await fixture(), db = installMapping(h);
  try {
    await h.approvals.stock(h.binding, 'translated-stock', { op: 'prompt', chat_id: h.route.channelId,
      prompt_kind: 'approval', prompt_id: 'abcdef.12345678', content: 'Stock text', options: [
        { id: 'once', label: 'Dopusti jednom', style: 'primary' }, { id: 'session', label: 'Dopusti sesiju' },
        { id: 'always', label: 'Uvijek dopusti' }, { id: 'deny', label: 'Odbij', style: 'danger' },
      ] });
    h.snapshots([{ ...h.prompt, choices: ['once', 'deny'] }]); h.approvals.sync();
    await until(() => h.events().some(e => e.metadata.contentKind === 'prompt'));
    expect(h.events().find(e => e.metadata.contentKind === 'prompt').metadata.prompt.options).toEqual([
      { id: 'once', label: 'Dopusti jednom', style: 'primary' }, { id: 'deny', label: 'Odbij', style: 'danger' },
    ]);
  } finally { db.close(); await h.close(); }
});

test('conflicting stock label catalogs fail closed with diagnostic evidence', async () => {
  const h = await fixture(), db = installMapping(h);
  try {
    const action = { op: 'prompt', chat_id: h.route.channelId, prompt_kind: 'approval', content: 'Stock text', options: [
      { id: 'once', label: 'Allow Once', style: 'primary' }, { id: 'deny', label: 'Deny', style: 'danger' },
    ] };
    await h.approvals.stock(h.binding, 'labels-first', { ...action, content: 'First stock confirmation', prompt_id: 'abcdef.11111111' });
    await h.approvals.stock(h.binding, 'labels-second', { ...action, content: 'Second stock confirmation', prompt_id: 'abcdef.22222222', options: [
      { id: 'once', label: 'Dopusti jednom', style: 'primary' }, { id: 'deny', label: 'Odbij', style: 'danger' },
    ] });
    h.snapshots([h.prompt]); h.approvals.sync();
    await until(() => h.codes().includes('hermes_approval_snapshot_failed'));
    expect(h.approvals.cards.cards(h.binding)).toHaveLength(0);
    expect(h.codes()).toContain('hermes_approval_native_unavailable');
    expect(h.events().every(e => e.metadata.contentKind === 'text')).toBe(true);
    expect(h.events().filter(e => e.type === 'message_created').map(e => e.content)).toEqual([
      'First stock confirmation\n\n' + instructions.both, 'Second stock confirmation\n\n' + instructions.both,
    ]);
  } finally { db.close(); await h.close(); }
});

test('the native bridge attaches before any persisted conversation mapping exists', async () => {
  const h = await fixture();
  try {
    h.approvals.sync();
    await until(() => h.codes().includes('hermes_approval_bridge_attach_ok'));
    expect(h.calls).toEqual([]);
    expect(h.approvals.cards.cards(h.binding)).toEqual([]);
    expect(h.codes()).toContain('hermes_approval_mapping_read_failed');
  } finally { await h.close(); }
});

for (const choice of ['once', 'session', 'always', 'deny']) test(`revocation during resume blocks native ${choice}`, async () => {
  const h = await fixture(false, true);
  try {
    const card = h.publish(); await h.answer(card, choice);
    const scope = JSON.parse(h.core.firstQueued(h.binding)!.frame).scope;
    h.beforeSnapshot(() => h.app.retireDevice(h.binding, scope.deviceId));
    await h.dispatch();
    expect(() => h.app.authorize(h.binding, scope)).toThrow('device_not_found');
    expect(h.calls.filter(c => c.method === 'approval.respond')).toEqual([]);
    expect(h.codes()).not.toContain('hermes_approval_answer_dispatched');
    expect(h.codes()).toContain('hermes_approval_answer_unknown');
    expect(h.core.firstQueued(h.binding)).toBeNull();
  } finally { await h.close(); }
});

for (const settled of [true, false]) test(`an early stock fallback and its later ${settled ? 'closed' : 'open'} card cannot cover a new stock request`, async () => {
  const h = await fixture();
  let db: Database | undefined;
  try {
    const action = { op: 'prompt', chat_id: h.route.channelId, prompt_kind: 'approval' };
    await h.approvals.stock(h.binding, 'early-A', { ...action, content: 'Fallback A' });
    db = installMapping(h);
    const a = h.publish();
    if (settled) h.approvals.cards.settle(h.binding, a, 'response_window_closed');
    h.snapshots(settled ? [] : [h.prompt]);
    await h.approvals.stock(h.binding, 'pending-B', { ...action, content: 'Fallback B' });
    h.approvals.sync();
    await until(() => h.calls.filter(c => c.method === 'session.resume').length >= 2);
    await Bun.sleep(20);
    expect(h.codes()).not.toContain('hermes_approval_stock_suppressed');
    h.snapshots([...(settled ? [] : [h.prompt]), { ...h.prompt, prompt_id: 'exact-B', command: 'x'.repeat(5000) }]);
    h.approvals.sync();
    await until(() => h.codes().includes('hermes_approval_snapshot_failed'));
    expect(h.events().filter(e => e.metadata.contentKind === 'text').map(e => e.content)).toEqual(['Fallback A', 'Fallback B']);
    expect(h.codes()).toContain('hermes_approval_native_unavailable');
  } finally { db?.close(); await h.close(); }
});

test('a closed native card without a stock projection cannot cover a new post-ACK request', async () => {
  const h = await fixture(false, true);
  try {
    const a = h.publish(); h.approvals.cards.settle(h.binding, a, 'response_window_closed');
    await h.approvals.stock(h.binding, 'pending-B', { op: 'prompt', chat_id: h.route.channelId, prompt_kind: 'approval', content: 'Fallback B' });
    h.approvals.sync();
    await until(() => h.calls.filter(c => c.method === 'session.resume').length >= 2);
    await Bun.sleep(20);
    expect(h.codes()).not.toContain('hermes_approval_stock_suppressed');
  } finally { await h.close(); }
});

test('native publication failure restores previously suppressed stock text', async () => {
  const h = await fixture(false, true);
  try {
    await h.approvals.stock(h.binding, 'suppressed-stock', { op: 'prompt', chat_id: h.route.channelId, prompt_kind: 'approval', content: 'Safe fallback' });
    h.snapshots([h.prompt]); h.approvals.sync();
    await until(() => h.codes().includes('hermes_approval_stock_suppressed'));
    h.snapshots([{ ...h.prompt, command: 'x'.repeat(5000) }]); h.approvals.sync();
    await until(() => h.codes().includes('hermes_approval_snapshot_failed'));
    expect(h.events().filter(e => e.metadata.contentKind === 'text').map(e => e.content)).toEqual(['Safe fallback']);
    expect(h.codes()).toContain('hermes_approval_native_unavailable');
  } finally { await h.close(); }
});

test('a card published after ACK can cover its text even when answered before the next poll', async () => {
  const h = await fixture(false, true);
  try {
    await h.approvals.stock(h.binding, 'quick-answer', { op: 'prompt', chat_id: h.route.channelId, prompt_kind: 'approval', content: 'Stock confirmation' });
    const card = h.publish(); h.approvals.cards.settle(h.binding, card, 'response_window_closed');
    h.approvals.sync();
    await until(() => h.codes().includes('hermes_approval_stock_suppressed'));
    expect(h.events().filter(e => e.metadata.contentKind === 'text')).toEqual([]);
    expect(h.codes()).not.toContain('hermes_approval_native_unavailable');
  } finally { await h.close(); }
});

test('publication failure restores the pending text without reviving a settled confirmation', async () => {
  const h = await fixture(false, true);
  try {
    const action = { op: 'prompt', chat_id: h.route.channelId, prompt_kind: 'approval' };
    await h.approvals.stock(h.binding, 'settled-stock', { ...action, content: 'Settled A text' });
    h.snapshots([h.prompt]); h.approvals.sync();
    await until(() => h.codes().includes('hermes_approval_stock_suppressed'));
    h.snapshots([]);
    await h.approvals.stock(h.binding, 'pending-stock', { ...action, content: 'Pending B text' });
    h.snapshots([{ ...h.prompt, prompt_id: 'exact-B', command: 'x'.repeat(5000) }]); h.approvals.sync();
    await until(() => h.codes().includes('hermes_approval_snapshot_failed'));
    expect(h.events().filter(e => e.metadata.contentKind === 'text').map(e => e.content)).toEqual(['Pending B text']);
    expect(h.codes()).toContain('hermes_approval_publication_failed');
  } finally { await h.close(); }
});

test('an unpublishable prompt preserves fallback and does not interrupt another conversation or prompt', async () => {
  const h = await fixture(false, true), db = new Database(join(h.connection.profile, 'state.db'));
  try {
    const other = { ...h.route, conversationId: crypto.randomUUID(), threadId: 'other-thread', origin: 'agent_thread' as const };
    h.core.putConversation(other);
    const key = `agent:main:relay:thread:${h.route.channelId}:other-thread`;
    db.query('INSERT INTO sessions(id,source,chat_id,thread_id) VALUES(?,?,?,?)').run('other-session', 'relay', h.route.channelId, other.threadId);
    db.query('INSERT INTO gateway_routing VALUES(?,?,?)').run('', key, JSON.stringify({ session_id: 'other-session', platform: 'relay', session_key: key,
      origin: { platform: 'relay', chat_id: h.route.channelId, user_id: h.core.binding(h.binding).owner_id, thread_id: other.threadId } }));
    const b = h.approvals.cards.publish(h.binding, other, h.connection, 'other-session', h.prompt);
    await h.approvals.stock(h.binding, 'bad-stock', { op: 'prompt', chat_id: h.route.channelId, prompt_kind: 'approval', content: 'Safe A fallback' });
    h.sessionSnapshot('session', [{ ...h.prompt, command: 'PRIVATE_OVERSIZE_SENTINEL'.repeat(300) }, { ...h.prompt, prompt_id: 'valid-neighbor' }]);
    h.sessionSnapshot('other-session', []); h.approvals.sync();
    await until(() => h.codes().includes('hermes_approval_snapshot_failed'));
    expect(h.calls.filter(c => c.method === 'session.resume').map(c => c.params.session_id)).toContain('other-session');
    expect(h.approvals.cards.get(h.binding, b.promptId)!.state).toBe('response_window_closed');
    expect(h.approvals.cards.cards(h.binding).some(c => c.target.prompt_id === 'valid-neighbor')).toBe(true);
    expect(h.events().filter(e => e.metadata.contentKind === 'text').map(e => e.content)).toEqual(['Safe A fallback']);
    expect(h.codes()).not.toContain('hermes_approval_bridge_detached');
    expect(h.codes()).toContain('hermes_approval_publication_failed');
    expect(h.codes()).toContain('hermes_approval_native_unavailable');
    expect(h.core.logs(1000).join()).not.toContain('PRIVATE_OVERSIZE_SENTINEL');
  } finally { db.close(); await h.close(); }
});


test('removing a binding retires its approval bridge and invalidates native callbacks', async () => {
  const h = await fixture(false, true);
  const close = spyOn(h.connection, 'close');
  try {
    h.snapshots([h.prompt]); h.approvals.sync();
    await until(() => h.calls.some(c => c.method === 'session.resume'));
    await until(() => !(h.approvals as any).bridges.get(h.binding)?.busy);
    const retiredFeed = h.feed();
    h.core.db.query('DELETE FROM bindings WHERE id=?').run(h.binding);
    h.approvals.sync();
    await Promise.resolve();
    expect(close).toHaveBeenCalledTimes(1);
    expect((h.approvals as any).bridges.size).toBe(0);
    retiredFeed({ type: 'approval.request', session_id: 'session', payload: h.prompt });
    expect(h.codes()).not.toContain('hermes_approval_event_failed');
    expect(h.codes()).toContain('hermes_approval_bridge_retired');
  } finally { close.mockRestore(); await h.close(); }
});

test('binding retirement closes a late native dial and shutdown joins its owner', async () => {
  const h = await fixture(false, true);
  await h.approvals.close();
  let release!: (connection: NativeConnection) => void, started!: () => void;
  const dialing = new Promise<void>(r => { started = r; });
  const close = spyOn(h.connection, 'close');
  const owner = new HermesApprovals(h.core, h.transport, new HermesActions(h.core, new MediaService(h.core), h.transport), () => {},
    { profileHomes: { default: h.connection.profile } }, async () => { started(); return new Promise(r => { release = r; }); });
  try {
    owner.sync(); await dialing;
    h.core.db.query('DELETE FROM bindings WHERE id=?').run(h.binding);
    owner.sync();
    let joined = false;
    const closing = owner.close().then(() => { joined = true; });
    await Promise.resolve(); expect(joined).toBe(false);
    release(h.connection); await closing;
    expect(close).toHaveBeenCalledTimes(1);
    expect((owner as any).bridges.size).toBe(0);
  } finally { release?.(h.connection); await owner.close(); close.mockRestore(); await h.close(); }
});


test('polling indexes avoid decoding terminal approval history for every conversation', async () => {
  const h = await fixture(false, true);
  try {
    const card = h.publish();
    h.core.transaction(() => {
      for (let i = 0; i < 1000; i++) {
        h.core.saveReceipt(h.binding, 'hermes_native_card', `historical-${i}`, 'state', { ...card, promptId: `historical-${i}`, state: 'outdated', conversationId: `old-${i}`, target: { ...card.target, execution_generation: 1 } }, 200);
        h.core.saveReceipt(h.binding, 'hermes_native_stock_pending', `stock-${i}`, 'state', { action: {}, conversationId: `old-${i}`, session: 'old-session', generation: 1, instance: h.connection.instance, profile: h.connection.profile, waiting: false, suppressed: false, snapshots: 2 }, 200);
      }
    });
    const reconcile = () => h.approvals.cards.reconcile(h.binding, { ...h.route, conversationId: 'empty-live-route' }, h.connection, 'session', 4, []);
    const labels = () => (h.approvals as any).labels(h.binding, h.connection, 'session', 4);
    reconcile(); labels();
    let decoded = 0;
    const original = h.core.receiptValue.bind(h.core);
    const read = spyOn(h.core, 'receiptValue').mockImplementation((id, scope, key, json) => {
      if (scope === 'hermes_native_card' || scope === 'hermes_native_stock_pending') decoded++;
      return original(id, scope, key, json);
    });
    try {
      for (let i = 0; i < 30; i++) { reconcile(); labels(); }
      expect(decoded).toBe(0);
      // Views are updated on mutations, and a rolled-back update cannot leave
      // cached consent history or projection labels at an uncommitted value.
      expect(() => h.core.transaction(() => {
        h.core.writeReceiptValue(h.binding, 'hermes_native_card', card.promptId, { ...card, state: 'outdated' });
        expect(h.approvals.cards.cards(h.binding).find(c => c.promptId === card.promptId)!.state).toBe('outdated');
        throw Error('rollback');
      })).toThrow('rollback');
      expect(h.approvals.cards.cards(h.binding).find(c => c.promptId === card.promptId)!.state).toBe('open');
    } finally { read.mockRestore(); }
  } finally { await h.close(); }
});

test('polling history views refresh after another process writes a receipt', async () => {
  const h = await fixture();
  const other = new DeliveryStore(h.core.dataDir);
  try {
    const card = h.publish();
    expect(h.approvals.cards.forConversation(h.binding, card.conversationId)).toHaveLength(1);
    other.writeReceiptValue(h.binding, 'hermes_native_card', card.promptId, { ...card, state: 'outdated' });
    expect(h.approvals.cards.forConversation(h.binding, card.conversationId)).toHaveLength(0);
    expect(h.approvals.cards.cards(h.binding).find(c => c.promptId === card.promptId)!.state).toBe('outdated');
  } finally { other.close(); await h.close(); }
});

test('removal keeps live binding subscriptions and fences queued retired work', async () => {
  const h = await fixture(false, true);
  await h.approvals.close();
  const survivor = h.core.createBinding('survivor').binding.id;
  let removedClosed = 0, survivorClosed = 0;
  const owner = new HermesApprovals(h.core, h.transport, new HermesActions(h.core, new MediaService(h.core), h.transport), () => {},
    { profileHomes: { default: h.connection.profile, survivor: h.connection.profile + '/survivor' } }, async home => ({
      instance: 'instance', profile: home,
      close() { if (home === h.connection.profile) removedClosed++; else survivorClosed++; },
      async rpc(_method, params) { return { session_id: params!.session_id, execution_generation: 4, prompts: [] }; },
    }));
  let release!: () => void;
  try {
    owner.sync();
    await until(() => (owner as any).bridges.get(h.binding)?.connection && (owner as any).bridges.get(survivor)?.connection);
    await until(() => !(owner as any).bridges.get(h.binding)?.busy && !(owner as any).bridges.get(survivor)?.busy);
    const bridge = (owner as any).bridges.get(h.binding);
    const held = (owner as any).serial(bridge, () => new Promise<void>(r => { release = r; })) as Promise<void>;
    let queuedRan = false;
    const queued = ((owner as any).serial(bridge, async () => { queuedRan = true; }) as Promise<void>).then(() => null, error => error);
    await Promise.resolve();
    h.core.db.query('DELETE FROM bindings WHERE id=?').run(h.binding);
    owner.sync();
    expect(removedClosed).toBe(1); expect(survivorClosed).toBe(0);
    expect((owner as any).bridges.has(survivor)).toBe(true);
    release(); await held; expect((await queued)?.message).toBe('native_stopped');
    expect(queuedRan).toBe(false);
  } finally { release?.(); await owner.close(); await h.close(); }
});

test('retirement during recovery cannot restore retired route subscriptions', async () => {
  const h = await fixture(false, true);
  let release!: () => void, started!: () => void;
  const waiting = new Promise<void>(r => { started = r; });
  const recover = spyOn(h.approvals.recovery!, 'reconcile').mockImplementation(async () => {
    started(); await new Promise<void>(r => { release = r; });
  });
  try {
    h.approvals.sync(); await waiting;
    const bridge = (h.approvals as any).bridges.get(h.binding);
    h.core.db.query('DELETE FROM bindings WHERE id=?').run(h.binding);
    h.approvals.sync(); release();
    await h.approvals.close();
    expect(bridge.routes.size).toBe(0);
    expect(h.codes()).toContain('hermes_approval_snapshot_failed');
  } finally { release?.(); recover.mockRestore(); await h.close(); }
});


test('default monotonic clock reads performance.now', async () => {
  const now = spyOn(performance, 'now').mockReturnValue(100000);
  let h: Awaited<ReturnType<typeof fixture>> | undefined;
  try {
    h = await fixture(false, true);
    now.mockClear();
    await h.approvals.stock(h.binding, 'default-clock', { op: 'prompt', chat_id: h.route.channelId, prompt_kind: 'approval', content: 'Stock request' });
    expect(now).toHaveBeenCalled();
  } finally { now.mockRestore(); await h?.close(); }
});
