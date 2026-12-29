// SPDX-License-Identifier: MIT
import { expect } from 'bun:test';
import { Database } from 'bun:sqlite';
import { existsSync, mkdirSync, mkdtempSync, rmSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { capabilities } from '../core/helpers';
import { stockHermesTest } from '../helpers/stock-hermes';
import { approvalTransport } from '../helpers/approval-harness';
import { createConnectorCore } from '../../src/core/index';

for (const route of ['root', 'thread']) stockHermesTest(`stock gateway SIGKILL (${route}): interrupted turn settles and same chat waits for discard then answers next send`, async ({ python, upstream }) => {
  const dir = mkdtempSync(join(resolve(import.meta.dir, '..'), '.c-'));
  for (const name of ['h', 'home', 'tmp', 'config', 'cache', 'runtime']) mkdirSync(join(dir, name), { mode: 0o700 });
  let h!: Awaited<ReturnType<typeof approvalTransport>>;
  const core = createConnectorCore({ async transport(store) { h = await approvalTransport(store); return h.transport; } });
  const config = { dataDir: join(dir, 'connector'), hermes: { profileHomes: { default: join(dir, 'h') } }, listen: { host: '127.0.0.1', port: 0 } };
  const created = await core.createBinding(config, 'default'), running = await core.startConnector(config);
  const enrolled: any = await (await fetch(running.listenUrl + '/relay/enroll', { method: 'POST', body: JSON.stringify({ gatewayId: created.binding.id, enrollmentToken: created.enrollmentToken }) })).json();
  h.scope();
  const until = async <T>(read: () => T | Promise<T>, predicate: (value: T) => boolean, code: string, within = 45000) => {
    const end = performance.now() + within;
    while (performance.now() < end) { const value = await read(); if (predicate(value)) return value; await Bun.sleep(50); }
    throw Error(code);
  };
  let child: ReturnType<typeof spawn> | undefined;
  function spawn() {
    const process = Bun.spawn([python, '-B', resolve(import.meta.dir, 'stock-approval.fixture.py')], { cwd: dir, stdin: 'pipe', stdout: 'pipe', stderr: 'pipe', env: {
      PATH: '/usr/bin:/bin', HOME: join(dir, 'home'), TMPDIR: join(dir, 'tmp'), HERMES_HOME: join(dir, 'h'), UNBOUND_APPROVAL_RUNTIME: dir,
      XDG_CONFIG_HOME: join(dir, 'config'), XDG_CACHE_HOME: join(dir, 'cache'), XDG_RUNTIME_DIR: join(dir, 'runtime'),
      PYTHONPATH: upstream, PYTHONDONTWRITEBYTECODE: '1', PYTHONUNBUFFERED: '1', NO_PROXY: '*',
      OPENAI_API_KEY: 'synthetic-loopback-only', HERMES_TELEMETRY_ENABLED: 'false',
    } });
    const stderr = new Response(process.stderr).text();
    process.stdin.write(JSON.stringify({ bootstrap: 'native', env: { GATEWAY_RELAY_ID: enrolled.gatewayId, GATEWAY_RELAY_SECRET: enrolled.secret, GATEWAY_RELAY_URL: running.listenUrl } }) + '\n');
    return { process, stderr };
  }
  async function ready() {
    const reader = child!.process.stdout.getReader(); let buffer = '';
    while (!buffer.includes('\n')) { const part = await reader.read(); if (part.done) throw Error('stock_fixture_closed'); buffer += new TextDecoder().decode(part.value); }
    expect(JSON.parse(buffer.split('\n')[0]!)).toEqual({ ready: true });
  }
  let db: Database | undefined;
  const timer = setTimeout(() => child?.process.kill('SIGKILL'), 130000);
  try {
    child = spawn(); await ready();
    const list = await h.send('conversations', { query: { protocolVersion: 3, accept: capabilities.join(','), ...h.scope(), after: 0, limit: 100 } });
    const root = list.body.conversations[0], conversationId = route === 'root' ? root.conversationId : crypto.randomUUID();
    const lostId = crypto.randomUUID(), nextId = crypto.randomUUID();
    const send = (text: string, clientMessageId: string) => h.send('actions', { type: 'send_text', channelId: root.channelId, conversationId, clientMessageId, text });
    expect((await send('CRASH_BLOCK', lostId)).operation).toBe('actions_result');
    await until(() => existsSync(join(dir, 'model-blocked')), Boolean, 'model_not_blocked');
    db = new Database(join(dir, 'h/state.db'), { readonly: true });
    // Stock may be committing the reply while this independent diagnostic
    // reader checks it. Match its bounded SQLite reader wait, without writes.
    db.exec('PRAGMA query_only=ON; PRAGMA busy_timeout=2000;');
    const admissions = () => db!.query<any, []>('SELECT admission_id,target_session_id,request_id,status,outcome,generation FROM session_admissions ORDER BY seq').all();
    const lost = admissions().find(r => r.request_id === lostId);
    expect(lost.status).toBe('started');
    expect(db.query<any, [string]>("SELECT role FROM messages WHERE session_id=? ORDER BY id").all(lost.target_session_id).map(r => r.role)).toEqual(['user']);
    // Only the gateway dies. A fresh process opens the same durable home and
    // credentials, as a systemd Restart=on-failure; the connector survives.
    child.process.kill('SIGKILL'); await child.process.exited; await child.stderr;
    child = spawn(); await ready();
    expect((await send('AFTER_CRASH', nextId)).operation).toBe('actions_result');
    const waiting = await until(() => h.events(), events => events.some(e => e.messageId === lostId && e.metadata.unfinished), 'discard_decision_missing');
    expect(admissions().find(r => r.request_id === lostId)).toMatchObject({ status: 'unknown' });
    expect(admissions().find(r => r.request_id === nextId)).toMatchObject({ status: 'queued' });
    expect(waiting.some(e => e.content === 'DONE_TITLE')).toBe(false);
    const decision = waiting.find(e => e.messageId === lostId && e.metadata.unfinished);
    const response = await h.send('recovery_discard', { conversationId, requestId: decision.metadata.unfinished });
    expect(response.operation).toBe('recovery_discard_result');
    await until(() => h.events(), events => events.some(e => e.content === 'DONE_TITLE'), 'same_chat_reply_missing');
    const page = await h.send('events', { query: { protocolVersion: 3, accept: capabilities.join(','), ...h.scope(), after: 0, limit: 100 } });
    expect(page.operation).toBe('events_result');
    const failed = page.body.events.filter((e: any) => e.messageId === lostId && e.metadata.interrupted === true);
    expect(failed, 'interrupted outgoing turn must reach the existing failure presentation').toHaveLength(1);
    expect(page.body.events.some((e: any) => e.content === 'DONE_TITLE'), 'next message must be answered after explicit discard').toBe(true);
    expect(page.body.events.findIndex((e: any) => e.metadata.interrupted)).toBeLessThan(page.body.events.findIndex((e: any) => e.content === 'DONE_TITLE'));
    const after = admissions();
    expect(after.find(r => r.request_id === lostId)).toMatchObject({ status: 'terminal', outcome: 'interrupted' });
    expect(after.find(r => r.request_id === nextId)).toMatchObject({ target_session_id: lost.target_session_id, status: 'terminal', outcome: 'completed' });
    expect(h.codes()).toContain('hermes_crash_recovery_interrupted');
    expect(h.codes()).toContain('hermes_crash_recovery_resolved');
    expect(h.codes().join()).not.toMatch(/CRASH_BLOCK|AFTER_CRASH|synthetic-loopback/);
  } finally {
    clearTimeout(timer); db?.close();
    if (child) { child.process.kill('SIGKILL'); await child.process.exited; await child.stderr; }
    await running.stop(); await h.close(); rmSync(dir, { recursive: true, force: true });
  }
}, 140000, true);
