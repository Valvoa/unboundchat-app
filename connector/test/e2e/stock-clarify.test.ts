// SPDX-License-Identifier: MIT
import { expect } from 'bun:test';
import { mkdirSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { capabilities } from '../core/helpers';
import { stockHermesTest } from '../helpers/stock-hermes';
import { approvalTransport } from '../helpers/approval-harness';
import { createConnectorCore } from '../../src/core/index';
import { connectNative } from '../../src/core/hermes-native-client';
import type { NativeConnection } from '../../src/core/hermes-native-client';

for (const scenario of ['minimum', 'native']) stockHermesTest(`stock ${scenario} clarify: exact request settlement, single choice, multi-select and Other`, async ({ python, upstream }) => {
  // Keep the direct socket within sun_path while confining every runtime write
  // to this worktree. Stock otherwise falls back to the system temporary dir.
  const dir = mkdtempSync(join(resolve(import.meta.dir, '..'), '.a-'));
  for (const name of ['h', 'home', 'tmp', 'config', 'cache', 'runtime', ...['A', 'B', 'C', 'D', 'E', 'F'].map(x => 'empty-' + x)]) mkdirSync(join(dir, name), { mode: 0o700 });
  let h!: Awaited<ReturnType<typeof approvalTransport>>;
  const core = createConnectorCore({ async transport(store) { h = await approvalTransport(store); return h.transport; } });
  const config = { dataDir: join(dir, 'connector'), hermes: { profileHomes: { default: join(dir, 'h') } }, listen: { host: '127.0.0.1', port: 0 } };
  const created = await core.createBinding(config, 'default'), running = await core.startConnector(config);
  const enrolled: any = await (await fetch(running.listenUrl + '/relay/enroll', { method: 'POST', body: JSON.stringify({ gatewayId: created.binding.id, enrollmentToken: created.enrollmentToken }) })).json();
  h.scope();
  const child = Bun.spawn([python, '-B', resolve(import.meta.dir, 'stock-clarify.fixture.py')], { cwd: dir, stdin: 'pipe', stdout: 'pipe', stderr: 'pipe', env: {
    PATH: '/usr/bin:/bin', HOME: join(dir, 'home'), TMPDIR: join(dir, 'tmp'), HERMES_HOME: join(dir, 'h'), UNBOUND_APPROVAL_RUNTIME: dir,
    XDG_CONFIG_HOME: join(dir, 'config'), XDG_CACHE_HOME: join(dir, 'cache'), XDG_RUNTIME_DIR: join(dir, 'runtime'),
    PYTHONPATH: upstream, PYTHONDONTWRITEBYTECODE: '1', PYTHONUNBUFFERED: '1', NO_PROXY: '*',
    OPENAI_API_KEY: 'synthetic-loopback-only', HERMES_TELEMETRY_ENABLED: 'false',
  } });
  const stderr = new Response(child.stderr).text();
  const timer = setTimeout(() => child.kill(), 180000);
  let native: NativeConnection | undefined;
  const until = async <T>(read: () => T | Promise<T>, predicate: (value: T) => boolean, code: string, within = 45000) => {
    const end = performance.now() + within;
    while (performance.now() < end) { const value = await read(); if (predicate(value)) return value; await Bun.sleep(50); }
    throw Error(code);
  };
  const cards = () => {
    const latest = new Map<string, any>();
    for (const event of h.events()) if (event.metadata.contentKind === 'prompt') latest.set(event.messageId, event);
    return [...latest.values()];
  };
  const open = () => cards().filter(e => e.metadata.prompt.state === 'open');

  const root = created.binding.id;
  const receipts = () => h.encrypted.entries<any>(root, 'core_receipt').map(r => r.value.value);
  const nativeRecord = (event: any) => receipts().find(r => r?.promptId === event.metadata.prompt.promptId && r.target);
  let channel = '', conversation = '';
  const send = async (label: string) => {
    const result = await h.send('actions', { type: 'send_text', channelId: channel, conversationId: conversation, clientMessageId: crypto.randomUUID(), text: 'CLARIFY_' + label });
    expect(result.operation).toBe('actions_result');
  };
  const done = async (label: string) => until(() => h.events(), events => events.some(e => e.content === 'DONE_' + label), 'stock_turn_timeout');
  const answer = async (event: any, optionId = 'c0', answerId = crypto.randomUUID(), answerText?: string) => h.send('actions', {
    type: 'answer_prompt', channelId: channel, conversationId: conversation, promptMessageId: event.messageId,
    promptId: event.metadata.prompt.promptId, promptVersion: event.metadata.prompt.promptVersion, optionId, answerId, ...(answerText === undefined ? {} : { answerText }),
  });
  try {
    child.stdin.write(JSON.stringify({ bootstrap: scenario === 'minimum' ? 'minimum' : 'native', env: { GATEWAY_RELAY_ID: enrolled.gatewayId, GATEWAY_RELAY_SECRET: enrolled.secret, GATEWAY_RELAY_URL: running.listenUrl } }) + '\n');
    const reader = child.stdout.getReader(); let buffer = '';
    while (!buffer.includes('\n')) { const part = await reader.read(); if (part.done) throw Error('stock_fixture_closed'); buffer += new TextDecoder().decode(part.value); }
    expect(JSON.parse(buffer.split('\n')[0]!)).toEqual({ ready: true });
    if (scenario !== 'minimum') await until(() => h.codes(), codes => codes.includes('hermes_clarify_bridge_attach_ok'), 'native_bridge_not_ready');
    const list = await h.send('conversations', { query: { protocolVersion: 3, accept: capabilities.join(','), ...h.scope(), after: 0, limit: 100 } });
    expect(list.operation).toBe('conversations_result');
    channel = list.body.conversations[0].channelId; conversation = crypto.randomUUID();
    await send('A');
    const a = (await until(open, cards => cards.length === 1, 'A_missing'))[0];
    if (scenario === 'minimum') {
      expect(a.metadata.prompt).not.toHaveProperty('multiSelect');
      expect(a.metadata.prompt.options.map((o: any) => o.id)).toEqual(['c0', 'c1', 'other']);
      expect((await answer(a)).operation).toBe('actions_result'); await done('A');
      await send('OTHER'); const other = (await until(open, cards => cards.length === 1, 'other_missing'))[0];
      expect((await answer(other, 'other')).operation).toBe('actions_result');
      // Stock's relay Other deliberately uses its ordinary typed-answer mechanism.
      await until(() => h.events(), e => e.some(e => e.content.includes('Type your answer')), 'stock_other_not_ready');
      const text = await h.send('actions', {type:'send_text',channelId:channel,conversationId:conversation,clientMessageId:crypto.randomUUID(),text:'Own exact answer'});
      expect(text.operation).toBe('actions_result'); await done('OTHER');
      expect(h.codes()).not.toContain('hermes_clarify_answer_dispatched');
    } else {
      expect(a.metadata.prompt.multiSelect).toBe(false);
      native = await connectNative(join(dir, 'h'), () => {}, () => {});
      const target = nativeRecord(a).target;
      const stopped = await h.send('actions', {type:'stop_run',channelId:channel,conversationId:conversation,clientActionId:crypto.randomUUID()});
      expect(stopped.operation).toBe('actions_result');
      await until(() => native!.rpc('session.resume', {session_id:target.session_id}), s => !s.prompts.some((p: any) => p.prompt_id === target.prompt_id), 'old_question_still_pending');
      await send('B'); const b = (await until(open, cards => cards.length === 1 && cards[0].messageId !== a.messageId, 'replacement_missing'))[0];
      const old = await answer(a);
      expect(old.operation).toBe('error');
      expect(['prompt_outdated','prompt_not_open']).toContain(old.body.code);
      const oldText = await answer(a, 'other', crypto.randomUUID(), '1,2');
      expect(oldText.operation).toBe('error');
      expect(['prompt_outdated','prompt_not_open']).toContain(oldText.body.code);
      const replacement = nativeRecord(b).target;
      const pending = await native.rpc('session.resume', {session_id:replacement.session_id});
      expect(pending.prompts.some((p: any) => p.prompt_id === replacement.prompt_id)).toBe(true);
      expect((await answer(b, 'c1')).operation).toBe('actions_result'); await done('B');
      await until(() => cards().find(c => c.messageId === b.messageId)?.metadata.prompt.state, s => s === 'acknowledged', 'single_settlement_missing');
      await send('MULTI'); const multi = (await until(open, cards => cards.length === 1, 'multi_missing'))[0];
      expect(multi.metadata.prompt.multiSelect).toBe(true);
      expect((await answer(multi, 'other', crypto.randomUUID(), '["Blue","Green","own, text"]')).operation).toBe('actions_result'); await done('MULTI');
      await send('OTHER'); const other = (await until(open, cards => cards.length === 1, 'other_missing'))[0];
      expect((await answer(other, 'other', crypto.randomUUID(), 'Own exact answer')).operation).toBe('actions_result'); await done('OTHER');
      await until(() => h.codes(), codes => codes.includes('hermes_clarify_stock_suppressed'), 'stock_suppression_missing');
      expect(cards().every(e => h.encrypted.get<any>(root, 'prompt', e.metadata.prompt.promptId)?.review.action.method === 'clarify.respond')).toBe(true);
    }
    const effects = readFileSync(join(dir, 'effects'), 'utf8').trim().split('\n').map(line => {
      const row = JSON.parse(line);
      return { label: row.label, response: JSON.parse(row.result).responses[0].user_response };
    });
    expect(effects.find(r => r.label === 'OTHER')?.response).toBe('Own exact answer');
    if (scenario === 'minimum') expect(effects.find(r => r.label === 'A')?.response).toBe('Blue');
    else {
      expect(effects.find(r => r.label === 'B')?.response).toBe('Green');
      expect(effects.find(r => r.label === 'MULTI')?.response).toEqual(['Blue', 'Green', 'own, text']);
      expect(effects.some(r => r.label === 'A')).toBe(false);
    }
  } finally {
    clearTimeout(timer); native?.close(); child.stdin.end();
    if (child.exitCode === null) child.kill(); await child.exited; await stderr;
    await running.stop(); await h.close(); rmSync(dir, { recursive: true, force: true });
  }
}, 190000, scenario !== 'minimum');
