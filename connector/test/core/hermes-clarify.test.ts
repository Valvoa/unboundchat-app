// SPDX-License-Identifier: MIT
import { test, expect } from 'bun:test';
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

async function fixture(attachFailure = false, mapped = false) {
  const scratch = resolve(import.meta.dir, '../../build/approval'); mkdirSync(scratch, { recursive: true });
  const dir = mkdtempSync(join(scratch, 'cards-')), core = new DeliveryStore(dir);
  const binding = core.createBinding('default').binding.id;
  const h = await approvalTransport(core), media = new MediaService(core), calls: { method: string; params: any }[] = [];
  let status = 'resolved', generation = 4, fail = false;
  let snapshotPrompts: any[] = [];
  const sessions = new Map<string, any[]>();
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
  const approvals = new HermesApprovals(core, h.transport, hermes, d => h.transport.publish(d), { profileHomes: { default: dir } }, async (_home, onEvent, onClose) => { if (attachFailure) throw Error('synthetic_attach_failure'); feed = onEvent; disconnected = onClose; return connection; }, 'clarify');
  const app = new Application(core, h.transport, media, () => {});
  app.hermesClarify = approvals; h.transport.attach(app); h.scope();
  const route = core.conversation(binding, core.binding(binding).root_id);
  const mappingDb = mapped ? installMapping({ connection, core, binding, route }) : undefined;
  const prompt = { kind: 'clarify' as const, prompt_id: 'exact-A', execution_generation: generation, question: 'QUESTION_SENTINEL', choices: ['Blue', 'Green'], multi_select: false };
  const publish = (p = prompt) => approvals.cards.publish(binding, route, connection, 'session', p);
  const answer = (card: ApprovalCard, optionId = 'c0', version = card.version, answerId = crypto.randomUUID(), answerText?: string) => h.send('actions', {
    type: 'answer_prompt', channelId: route.channelId, conversationId: route.conversationId,
    promptMessageId: card.messageId, promptId: card.promptId, optionId, answerId, promptVersion: version, ...(answerText === undefined ? {} : { answerText }),
  });
  const dispatch = async () => { const row = core.firstQueued(binding); if (row) await approvals.dispatch(app, binding, row); };
  return { ...h, core, approvals, app, route, prompt, calls, connection, publish, answer, dispatch,
    feed() { return feed; },
    failSnapshot() { snapshotFailure = true; },
    beforeReply(callback: () => void) { beforeReply = callback; },
    beforeSnapshot(callback: () => void) { beforeSnapshot = callback; },
    snapshots(prompts: any[]) { snapshotPrompts = prompts; },
    sessionSnapshot(session: string, prompts: any[]) { sessions.set(session, prompts); },
    result(value: string) { status = value; }, lost() { fail = true; }, generation(value: number) { generation = value; },
    async close() { await approvals.close(); mappingDb?.close(); await h.close(); core.close(); rmSync(dir, { recursive: true, force: true }); },
  };
}

function installMapping(h: { connection: NativeConnection; core: DeliveryStore; binding: string; route: ReturnType<DeliveryStore['conversation']> }) {
  const db = new Database(join(h.connection.profile, 'state.db'));
  db.exec('CREATE TABLE sessions(id TEXT,source TEXT,chat_id TEXT,thread_id TEXT,parent_session_id TEXT,end_reason TEXT,model_config TEXT); CREATE TABLE gateway_routing(scope TEXT,session_key TEXT,entry_json TEXT)');
  db.query('INSERT INTO sessions(id,source,chat_id,thread_id) VALUES(?,?,?,NULL)').run('session', 'relay', h.route.channelId);
  const key = `agent:main:relay:group:${h.route.channelId}`;
  db.query('INSERT INTO gateway_routing VALUES(?,?,?)').run('', key, JSON.stringify({ session_id: 'session', platform: 'relay', session_key: key,
    origin: { platform: 'relay', chat_id: h.route.channelId, user_id: h.core.binding(h.binding).owner_id, thread_id: null } }));
  return db;
}

test('native clarify binds the exact tuple, settles stale A and leaves replacement B pending', async () => {
  const h = await fixture(false, true);
  try {
    const a = h.publish();
    expect(h.events().at(-1).metadata.prompt).toMatchObject({kind: 'clarify', multiSelect: false});
    const b = h.publish({...h.prompt, prompt_id: 'exact-B'});
    h.snapshots([{...h.prompt, prompt_id: 'exact-B'}]); h.result('already_resolved');
    expect((await h.answer(a)).operation).toBe('actions_result');
    await h.dispatch();
    expect(h.calls.filter(c => c.method === 'clarify.respond')).toEqual([{method: 'clarify.respond', params: {
      session_id: 'session', execution_generation: 4, prompt_id: 'exact-A', answer: 'Blue'
    }}]);
    expect(h.approvals.cards.get(h.binding, a.promptId)!.state).toBe('response_window_closed');
    expect(h.approvals.cards.get(h.binding, b.promptId)!.state).toBe('open');
    expect(h.codes()).toContain('hermes_clarify_answer_already_resolved');
  } finally { await h.close(); }
});

for (const multi of [false, true]) test(`native clarify single choice uses stock answer composition multi=${multi}`, async () => {
  const h = await fixture(false, true);
  try {
    const card = h.publish({...h.prompt, multi_select: multi, choices: ['Blue (Recommended)', 'Green']});
    await h.answer(card); await h.dispatch();
    expect(h.calls.find(c => c.method === 'clarify.respond')!.params.answer).toBe(multi ? '["Blue"]' : 'Blue');
    expect(h.events().at(-1).metadata.prompt.state).toBe('acknowledged');
  } finally { await h.close(); }
});

for (const text of ['My exact own answer', '["Blue","Green","a,b"]']) test('native text is sent to the exact clarify request without a relay message: ' + text.length, async () => {
  const h = await fixture(false, true);
  try {
    const card = h.publish({...h.prompt, multi_select: text.startsWith('[')});
    expect((await h.answer(card, 'other', card.version, crypto.randomUUID(), text)).operation).toBe('actions_result');
    expect(h.core.firstQueued(h.binding)!.frame).not.toContain('prompt_response');
    await h.dispatch();
    expect(h.calls.find(c => c.method === 'clarify.respond')!.params).toEqual({session_id: 'session', execution_generation: 4, prompt_id: 'exact-A', answer: text});
    expect(h.core.firstQueued(h.binding)).toBeNull();
    expect(h.core.logs(1000).join()).not.toContain(text);
  } finally { await h.close(); }
});

for (const [status, state] of [['stale_generation', 'outdated'], ['lost', 'outcome_unknown']] as const) test(`clarify ${status} stays honest and never replays`, async () => {
  const h = await fixture(false, true);
  try {
    const card = h.publish(); await h.answer(card);
    const row = h.core.firstQueued(h.binding)!;
    if (status === 'lost') h.lost(); else h.result(status!);
    await h.dispatch(); await h.approvals.dispatch(h.app, h.binding, row);
    expect(h.calls.filter(c => c.method === 'clarify.respond')).toHaveLength(1);
    expect(h.approvals.cards.get(h.binding, card.promptId)!.state).toBe(state);
    expect(h.codes()).toContain('hermes_clarify_answer_' + (status === 'lost' ? 'unknown' : 'stale'));
  } finally { await h.close(); }
});

test('no native interface preserves stock clarify c0 and Other without inventing settlement', async () => {
  const h = await fixture(true, true);
  try {
    await h.approvals.stock(h.binding, 'stock-fallback', {op: 'prompt', chat_id: h.route.channelId, prompt_kind: 'clarify', prompt_id: 'abcdef.12345678', content: 'Question', options: [{id:'c0',label:'Blue'}, {id:'c1',label:'Green'}, {id:'other',label:'✏️ Other (type your answer)'}]});
    const event = h.events().at(-1);
    expect(event.metadata.prompt.kind).toBe('clarify');
    expect(event.metadata.prompt).not.toHaveProperty('multiSelect');
    const result = await h.send('actions', {type:'answer_prompt', channelId:h.route.channelId, conversationId:h.route.conversationId, promptMessageId:event.messageId, promptId:event.metadata.prompt.promptId, optionId:'c0', answerId:crypto.randomUUID(), promptVersion:event.metadata.prompt.promptVersion});
    expect(result.operation).toBe('actions_result');
    expect(JSON.parse(h.core.firstQueued(h.binding)!.frame).event.prompt_response.option_id).toBe('c0');
    expect(h.calls.filter(c => c.method === 'clarify.respond')).toEqual([]);
  } finally { await h.close(); }
});
