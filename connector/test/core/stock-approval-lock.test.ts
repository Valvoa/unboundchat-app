// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { Database } from 'bun:sqlite';
import { mkdtempSync, rmSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { DeliveryStore } from '../../src/core/store';
import { MediaService } from '../../src/core/media';
import { HermesActions } from '../../src/core/hermes-actions';
import { HermesApprovals } from '../../src/core/hermes-approvals';
import { Application } from '../../src/core/application';
import { approvalTransport } from '../helpers/approval-harness';
import type { NativeConnection } from '../../src/core/hermes-native-client';

for (const locked of [false, true]) test(`an ${locked ? 'unavailable' : 'available'} routing database must not settle an unanswered approval`, async () => {
  const dir = mkdtempSync(join(resolve(import.meta.dir), '.approval-lock-'));
  const store = new DeliveryStore(join(dir, 'connector'));
  const binding = store.createBinding('default').binding.id;
  const h = await approvalTransport(store), media = new MediaService(store);
  const route = store.conversation(binding, store.binding(binding).root_id);
  const db = new Database(join(dir, 'state.db'));
  db.exec('CREATE TABLE sessions(id TEXT,source TEXT,chat_id TEXT,thread_id TEXT,parent_session_id TEXT,end_reason TEXT,model_config TEXT); CREATE TABLE gateway_routing(scope TEXT,session_key TEXT,entry_json TEXT)');
  db.query('INSERT INTO sessions(id,source,chat_id,thread_id) VALUES(?,?,?,NULL)').run('session', 'relay', route.channelId);
  const key = `agent:main:relay:group:${route.channelId}`;
  db.query('INSERT INTO gateway_routing VALUES(?,?,?)').run('', key, JSON.stringify({ session_id: 'session', platform: 'relay', session_key: key,
    origin: { platform: 'relay', chat_id: route.channelId, user_id: store.binding(binding).owner_id, thread_id: null } }));
  const prompt = { kind: 'approval', prompt_id: 'first', execution_generation: 4, command: 'SYNTHETIC_COMMAND', description: '', choices: ['once', 'deny'] };
  let pending = [prompt, { ...prompt, prompt_id: 'second' }];
  const native: NativeConnection = { profile: dir, instance: 'instance', close() {}, async rpc(method, params) {
    if (method === 'session.resume') return { session_id: 'session', execution_generation: 4, prompts: [...pending] };
    pending = pending.filter(p => p.prompt_id !== params!.prompt_id);
    return { status: 'resolved', prompt_id: params!.prompt_id };
  } };
  const approvals = new HermesApprovals(store, h.transport, new HermesActions(store, media, h.transport), d => h.transport.publish(d),
    { profileHomes: { default: dir } }, async () => native);
  const app = new Application(store, h.transport, media, () => {});
  app.hermesApprovals = approvals; h.transport.attach(app); h.scope();
  let release: Promise<void> | undefined;
  try {
    const first = approvals.cards.publish(binding, route, native, 'session', prompt);
    const second = approvals.cards.publish(binding, route, native, 'session', { ...prompt, prompt_id: 'second' });
    expect((await h.send('actions', { type: 'answer_prompt', channelId: route.channelId, conversationId: route.conversationId,
      promptMessageId: second.messageId, promptId: second.promptId, optionId: 'once', answerId: crypto.randomUUID(), promptVersion: second.version })).operation).toBe('actions_result');
    await approvals.dispatch(app, binding, store.firstQueued(binding)!);
    expect(approvals.cards.get(binding, first.promptId)!.state).toBe('open');
    // A writer delayed past the reader's 100 ms busy budget is unavailable;
    // it is not evidence that the conversation changed or the prompt ended.
    if (locked) db.exec('BEGIN EXCLUSIVE');
    release = Bun.sleep(300).then(() => { if (locked) db.exec('ROLLBACK'); });
    approvals.sync();
    await release;
    if (locked) expect(h.codes()).toContain('hermes_approval_mapping_read_failed');
    expect((await native.rpc('session.resume', { session_id: 'session' })).prompts.map((p: typeof prompt) => p.prompt_id)).toEqual(['first']);
    expect(approvals.cards.get(binding, second.promptId)!.state).toBe('acknowledged');
    expect(approvals.cards.get(binding, first.promptId)!.state).toBe('open');
  } finally {
    await release; db.close(); await approvals.close(); await h.close(); store.close();
    rmSync(dir, { recursive: true, force: true });
  }
});
