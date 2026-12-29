// SPDX-License-Identifier: MIT
import { Database } from 'bun:sqlite';
import { expect, test } from 'bun:test';
import { mkdirSync, mkdtempSync, rmSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { Application } from '../../src/core/application';
import { HermesActions } from '../../src/core/hermes-actions';
import { HermesApprovals } from '../../src/core/hermes-approvals';
import type { NativeConnection } from '../../src/core/hermes-native-client';
import { MediaService } from '../../src/core/media';
import { DeliveryStore } from '../../src/core/store';
import { approvalTransport } from '../helpers/approval-harness';

for (const first of ['approval', 'clarify'] as const) test(`both bridges recover once with ${first} constructed first`, async () => {
  const scratch = resolve(import.meta.dir, '../../build/recovery'); mkdirSync(scratch, { recursive: true });
  const dir = mkdtempSync(join(scratch, 'bridges-')), core = new DeliveryStore(dir);
  const binding = core.createBinding('default').binding.id, h = await approvalTransport(core);
  const stock = new Database(join(dir, 'state.db'));
  const media = new MediaService(core), hermes = new HermesActions(core, media, h.transport);
  const app = new Application(core, h.transport, media, () => {});
  const bridges = new Map<'approval' | 'clarify', HermesApprovals>();
  const calls: { kind: string; method: string; params: any }[] = [];
  let status = 'unknown';
  try {
    h.transport.attach(app);
    const route = core.conversation(binding, core.binding(binding).root_id), input = crypto.randomUUID();
    await h.send('actions', { type: 'send_text', channelId: route.channelId, conversationId: route.conversationId,
      clientMessageId: input, text: 'PRIVATE_BRIDGE_CRASH_CONTENT' });
    stock.exec('CREATE TABLE sessions(id TEXT,source TEXT,chat_id TEXT,thread_id TEXT,parent_session_id TEXT,end_reason TEXT,model_config TEXT); CREATE TABLE gateway_routing(scope TEXT,session_key TEXT,entry_json TEXT); CREATE TABLE session_admissions(admission_id TEXT,target_session_id TEXT,request_id TEXT,generation INTEGER,principal_id TEXT)');
    stock.query('INSERT INTO sessions(id,source,chat_id,thread_id) VALUES(?,?,?,NULL)').run('session', 'relay', route.channelId);
    const key = `agent:main:relay:group:${route.channelId}`;
    stock.query('INSERT INTO gateway_routing VALUES(?,?,?)').run('', key, JSON.stringify({ session_id: 'session', platform: 'relay', session_key: key,
      origin: { platform: 'relay', chat_id: route.channelId, user_id: core.binding(binding).owner_id, thread_id: null } }));
    const principal = 'messaging:' + JSON.stringify([null, 'relay', route.channelId, route.threadId, core.binding(binding).owner_id]);
    stock.query('INSERT INTO session_admissions VALUES(?,?,?,?,?)').run('lost', 'session', input, 4, principal);
    for (const kind of [first, first === 'approval' ? 'clarify' : 'approval'] as const) {
      const connection: NativeConnection = { instance: 'new-owner', profile: dir, close() {}, async rpc(method, params) {
        calls.push({ kind, method, params });
        if (method === 'session.resume') return { session_id: 'session', execution_generation: 4, authority_epoch: 2, prompts: [],
          pending: status === 'unknown' ? [{ admission_id: 'lost', input_id: input, status, execution_generation: 4, authority_epoch: 1 }] : [] };
        if (method === 'prompt.resolve_unknown') { status = 'terminal'; throw Error('native_rpc_unknown'); }
        return { admission_id: 'lost', status, execution_generation: 4, outcome: status === 'terminal' ? 'interrupted' : null };
      } };
      bridges.set(kind, new HermesApprovals(core, h.transport, hermes, d => h.transport.publish(d),
        { profileHomes: { default: dir } }, async () => connection, kind));
    }
    app.hermesApprovals = bridges.get('approval')!; app.hermesClarify = bridges.get('clarify')!;
    const poll = () => {
      const requestId = crypto.randomUUID();
      return Promise.all([...bridges].map(([kind, bridge]) => bridge.stock(binding, requestId, {
        op: 'prompt', chat_id: route.channelId, prompt_kind: kind, prompt_id: 'abcdef.12345678', content: 'STOCK_PROMPT_CONTENT',
        options: kind === 'approval' ? [{ id: 'once', label: 'Allow Once', style: 'primary' }, { id: 'deny', label: 'Deny', style: 'danger' }]
          : [{ id: 'c0', label: 'Blue' }, { id: 'other', label: 'Other' }],
      })));
    };
    await poll();
    expect(new Set(calls.filter(c => c.method === 'session.resume').map(c => c.kind)).size).toBe(2);
    const offers = () => h.events().filter(e => e.metadata.unfinished);
    expect(offers()).toHaveLength(1);
    expect(calls.filter(c => c.method === 'prompt.receipt').map(c => c.kind)).toEqual(['approval']);
    expect(h.codes().filter(c => c === 'hermes_crash_recovery_enabled')).toHaveLength(1);
    expect(h.codes().filter(c => c === 'hermes_crash_recovery_started')).toHaveLength(1);
    expect(h.codes()).toContain('hermes_approval_native_enabled');
    expect(h.codes()).toContain('hermes_clarify_native_enabled');
    const recoveryKey = offers()[0]!.metadata.unfinished;
    // Kind-scoped stock receipts and recovery consent remain independent.
    const scopes = core.db.query<{ scope: string }, [string]>('SELECT DISTINCT scope FROM receipts WHERE binding_id=?').all(binding).map(r => r.scope);
    expect(scopes).toContain('hermes_native_stock_ack');
    expect(scopes).toContain('hermes_native_clarify_stock_ack');
    expect(scopes).toContain('hermes_crash_recovery');
    await expect(app.hermesClarify!.discard(binding, route.conversationId, recoveryKey, () => {})).rejects.toThrow('native_recovery_unavailable');
    expect(h.codes()).toContain('hermes_crash_recovery_unavailable');
    expect(calls.some(c => c.method === 'prompt.resolve_unknown')).toBe(false);
    const discard = async () => {
      const response = await h.send('recovery_discard', { conversationId: route.conversationId, requestId: recoveryKey });
      expect(response.operation).toBe('recovery_discard_result');
      return response.body.state;
    };
    // Competing taps and a lost mutation reply must use the approval owner's
    // serialized lane; clarify's socket can never resolve the same admission.
    expect(await Promise.all([discard(), discard()])).toEqual(['interrupted', 'interrupted']);
    await poll(); await discard();
    expect(offers()).toHaveLength(1);
    expect(h.events().filter(e => e.metadata.interrupted)).toHaveLength(1);
    expect(calls.filter(c => c.method === 'prompt.resolve_unknown')).toEqual([{ kind: 'approval', method: 'prompt.resolve_unknown',
      params: { session_id: 'session', admission_id: 'lost', execution_generation: 4 } }]);
    expect(calls.filter(c => c.kind === 'clarify').every(c => c.method === 'session.resume')).toBe(true);
    expect(h.codes()).toContain('hermes_crash_recovery_degraded');
    expect(h.codes()).toContain('hermes_crash_recovery_resolved');
    expect(core.logs(1000).join()).not.toMatch(/PRIVATE_BRIDGE_CRASH_CONTENT|STOCK_PROMPT_CONTENT/);
  } finally {
    await Promise.all([...bridges.values()].map(b => b.close()));
    await h.close(); stock.close(); core.close(); rmSync(dir, { recursive: true, force: true });
  }
});
