// SPDX-License-Identifier: MIT
import { afterEach, beforeEach, expect, test } from 'bun:test';
import { Database } from 'bun:sqlite';
import { mkdtempSync, mkdirSync, readFileSync, writeFileSync, rmSync, renameSync, existsSync } from 'node:fs';
import { join } from 'node:path';
import { homedir } from 'node:os';
import { DeliveryStore } from '../../src/core/store';
import { HermesHistorySource } from '../../src/core/hermes-history-source';
import { hermesProfileHome, hermesStatePath } from '../../src/core/hermes-state-path';
import { HistoryImports } from '../../src/e2e/history-import';
import { E2EStore } from '../../src/e2e/store';

let dir: string, path: string, core: DeliveryStore, store: E2EStore, db: Database, binding: string, imports: HistoryImports;
const job = 'a'.repeat(32), owner = 'b'.repeat(32);
beforeEach(() => {
  dir = mkdtempSync(join(import.meta.dir, '.history-')); path = join(dir, 'state.db');
  db = new Database(path);
  db.exec(readFileSync(join(import.meta.dir, '../fixtures/hermes-history.sql'), 'utf8'));
  core = new DeliveryStore(join(dir, 'connector'));
  binding = core.createBinding('default').binding.id;
  store = new E2EStore(core.db, new Uint8Array(32).fill(9));
  imports = new HistoryImports(core, store, binding, () => new HermesHistorySource(path));
});
afterEach(() => { db.close(); store.destroy(); core.close(); rmSync(dir, { recursive: true, force: true }); });
function session(id: string, source = 'telegram', parent: string | null = null, end: string | null = null, config: any = null, thread: string | null = null) {
  db.query('INSERT INTO sessions(id,source,title,started_at,message_count,parent_session_id,end_reason,model_config,thread_id) VALUES(?,?,?,?,?,?,?,?,?)').run(id, source, `private-canary-${id}`, 100, 2, parent, end, config && JSON.stringify(config), thread);
}
function message(sid: string, text: string, role = 'user', identity: string | null = null, summary = 0) {
  db.query('INSERT INTO messages(session_id,role,content,timestamp,display_identity,_compressed_summary) VALUES(?,?,?,?,?,?)').run(sid, role, text, 101, identity && Buffer.from(identity, 'hex'), summary);
}
function call(r: any): any { return imports.handle(owner, r); }
function begin(sid = 's') { return call({ command: 'begin', job, session: sid }); }
function page(cursor = { after: 0, offset: 0 }): any { return call({ command: 'page', job, cursor }); }

test('stock schema read-only source; chains merge, new/branch/reset stay separate, known relay skipped', () => {
  session('s', 'telegram', null, 'compression'); session('tip', 'telegram', 's');
  session('new'); session('branch', 'telegram', 's', null, { _branched_from: 's' });
  session('reset', 'telegram', 's', null, { _reset_from: 's' });
  const root = core.binding(binding).root_id;
  session('relay', 'relay', null, null, null, root);
  // createBinding already registers the known UnboundChat root.
  const before = readFileSync(path);
  const list = call({ command: 'list', after: '', limit: 2 });
  expect(list.sessions.map((s: any) => s.session)).toEqual(['branch', 'new']);
  const rest = call({ command: 'list', after: list.next, limit: 20 });
  expect(rest.sessions.map((s: any) => s.session)).toEqual(['reset', 's']);
  expect(rest.sessions[1]).toMatchObject({ importedFrom: 'telegram', messageCount: 4, readOnly: true, startedAt: 100000 });
  const ro = new HermesHistorySource(path);
  expect(() => ro.db.exec("DELETE FROM sessions")).toThrow(); ro.close();
  expect(readFileSync(path)).toEqual(before);
  expect(existsSync(path + '-journal')).toBe(false);
});

test('history keeps roles/times, dedups carried rows, excludes summaries and emits no media URL', () => {
  session('s', 'telegram', null, 'compression'); session('tip', 'telegram', 's');
  message('s', 'ask', 'user', 'ab'.repeat(32)); message('tip', 'ask', 'user', 'ab'.repeat(32));
  message('tip', 'summary', 'system', null, 1);
  message('tip', '\0json:' + JSON.stringify([{ type: 'text', text: 'answer' }, { type: 'image_url', image_url: { url: 'https://private-canary/image' } }]), 'assistant');
  begin(); let cursor = { after: 0, offset: 0 }; const events = [];
  for (let n = 0; n < 10; n++) { const p = page(cursor); events.push(...p.events); cursor = p.next; if (p.state === 'complete') break; }
  expect(events.map(e => e.role)).toEqual(['user', 'assistant']);
  expect(events[1]).toMatchObject({ text: 'answer', unavailableMedia: 1, at: 101000 });
  expect(JSON.stringify(events)).not.toContain('private-canary');
  expect(core.logs(100).join()).not.toContain('private-canary');
});

test('exact pages survive restart, cancel blocks them, resume continues and re-import IDs stay stable', () => {
  session('s'); message('s', '🦀'.repeat(14000)); begin();
  const first = page(); expect([...first.events[0].text]).toHaveLength(6000);
  call({ command: 'cancel', job });
  store.destroy(); core.close();
  core = new DeliveryStore(join(dir, 'connector'));
  store = new E2EStore(core.db, new Uint8Array(32).fill(9));
  imports = new HistoryImports(core, store, binding, () => new HermesHistorySource(path));
  expect(() => page()).toThrow('history_import_cancelled');
  call({ command: 'resume', job }); expect(page()).toEqual(first);
  const second = page(first.next), last = page(second.next);
  expect(last.state).toBe('complete');
  expect([...first.events[0].text + second.events[0].text + last.events[0].text]).toHaveLength(14000);
  const nextJob = 'c'.repeat(32);
  call({ command: 'begin', job: nextJob, session: 's' });
  expect(call({ command: 'page', job: nextJob, cursor: { after: 0, offset: 0 } }).events[0].id).toBe(first.events[0].id);
});

test('profile/job ownership, changed begin and out-of-order cursor fail with content-free failure logs', () => {
  session('s'); begin();
  expect(() => imports.handle('d'.repeat(32), { command: 'page', job, cursor: { after: 0, offset: 0 } })).toThrow('history_job_unavailable');
  expect(() => call({ command: 'begin', job, session: 'other' })).toThrow('idempotency_conflict');
  expect(() => page({ after: 99, offset: 0 })).toThrow('history_cursor_invalid');
  expect(core.logs(100).filter(l => l.includes('history_import_failed'))).toHaveLength(3);
  expect(() => hermesProfileHome('../escape')).toThrow('history_profile_invalid');
});

test('source replacement, oversize messages and schema errors fail without losing cursor', () => {
  session('s'); message('s', 'x'.repeat(262145)); begin();
  expect(() => page()).toThrow('history_message_limit');
  expect(store.get<any>(binding, 'history_job', job).next).toEqual({ after: 0, offset: 0 });
  renameSync(path, path + '.old'); const replacement = new Database(path);
  replacement.exec(readFileSync(join(import.meta.dir, '../fixtures/hermes-history.sql'), 'utf8'));
  expect(() => page()).toThrow('history_source_changed');
  replacement.exec('DROP TABLE messages'); replacement.close();
  expect(() => page()).toThrow('history_schema_unsupported');
  expect(core.logs(100).filter(l => l.includes('history_import_failed'))).toHaveLength(3);
});

test('begin high water excludes messages added later', () => {
  session('s'); message('s', 'old'); begin(); message('s', 'new');
  const p = page(); expect(p.state).toBe('complete'); expect(p.events[0].text).toBe('old');
});

test('real encrypted transport carries historical pages and blocks imported mutations', async () => {
  const { createIdentity } = await import('../../src/e2e/pairing');
  const { E2EAppTransport } = await import('../../src/e2e/transport');
  const { signList, buildEnvelope, newHeader, openEnvelope } = await import('../../src/e2e/wire');
  const { random, publicKey, hex } = await import('../../src/e2e/crypto');
  const { Application } = await import('../../src/core/application');
  const { MediaService } = await import('../../src/core/media');
  session('s'); message('s', 'private-canary-message', 'assistant');
  const self = createIdentity(), phone = createIdentity(true), legacy = createIdentity(), key = random(32);
  const list = signList({ v: 1, binding, epoch: 1, previous: '00'.repeat(32), owner_key: hex(publicKey('Ed25519', key)), connector: self.device, devices: [phone.device, legacy.device].sort((a, b) => a.id.localeCompare(b.id)) }, 'owner', key);
  store.install(list, list.body.owner_key);
  const transport = new E2EAppTransport(store, binding, self, {
    send: async () => {}, receive: async () => { throw Error('not_used'); }, close: async () => {},
  }, code => core.log(code), { history: imports });
  const app = new Application(core, transport, new MediaService(core), () => {}); transport.attach(app);
  const scope = transport.enrollScope(phone.device.id);
  const legacyScope = transport.enrollScope(legacy.device.id);
  const sequences = new Map<string, number>();
  const send = async (operation: string, body: unknown, device = phone) => {
    const id = hex(random(16)), p = { kind: 'app_v3', operation, request_id: id, scope: device === phone ? scope : legacyScope, body, preview: null };
    const sequence = (sequences.get(device.device.id) ?? 0) + 1; sequences.set(device.device.id, sequence);
    await transport.receive(buildEnvelope(newHeader(list, device.device.id, sequence, p), p, list, device.signing));
    return store.outgoing(binding, self.device.id).map(e => ({ e, p: openEnvelope(e, phone.device.id, phone.encryption, list) })).find(r => r.p.request_id === id)!;
  };
  try {
    const blocked = await send('history_import_v1', { command: 'begin', job, session: 's' });
    expect(blocked.p.body.code).toBe('history_peers_upgrade_required');
    expect(store.get(binding, 'history_job', job)).toBeNull();
    await send('protocol', { maxVersion: 3, accept: ['history_import_v1'] }, legacy);
    const first = await send('history_import_v1', { command: 'begin', job, session: 's' });
    expect(first.p.operation).toBe('history_import_v1_result');
    const result = await send('history_import_v1', { command: 'page', job, cursor: { after: 0, offset: 0 } });
    expect(result.p.body.events[0]).toMatchObject({ role: 'assistant', text: 'private-canary-message', at: 101000 });
    expect(result.e.header.notify_class).toBe('silent');
    expect(JSON.stringify(result.e)).not.toContain('private-canary');
    expect(result.p.preview).toBeNull();
    await send('protocol', { maxVersion: 3, accept: [] }, legacy);
    expect((await send('history_import_v1', { command: 'page', job, cursor: { after: 0, offset: 0 } })).p.body.code).toBe('history_peers_upgrade_required');
    expect((await send('patch_conversation', { conversationId: first.p.body.session.conversation, request: {} })).p.body.code).toBe('import_read_only');
    expect(core.count('queue', binding)).toBe(0);
    expect(core.count('events', binding)).toBe(0);
    expect(core.logs(100).join()).not.toContain('private-canary');
  } finally { await transport.close(); }
});


test('bounded packed pages import a long transcript and preserve distinct new sessions', () => {
  // Publish the fixture atomically; per-row autocommits measure disk fsync
  // latency rather than the bounded import's seven page transactions.
  db.transaction(() => {
    session('s'); session('other');
    for (let n = 0; n < 100; n++) message('s', `item ${n}`, n % 2 ? 'assistant' : 'user');
  })();
  begin(); let cursor = { after: 0, offset: 0 }, count = 0, pages = 0;
  for (;;) {
    const p = page(cursor); count += p.events.length; pages++;
    expect(p.events.length).toBeLessThanOrEqual(16);
    expect(Buffer.byteLength(JSON.stringify(p))).toBeLessThanOrEqual(49152);
    cursor = p.next; if (p.state === 'complete') break;
    if (pages > 20) throw Error('page_did_not_advance');
  }
  expect(count).toBe(100); expect(pages).toBe(7);
});

test('cycles fail closed with a stable source code', () => {
  session('s', 'telegram', 'tip', 'compression'); session('tip', 'telegram', 's', 'compression');
  expect(() => begin()).toThrow('history_chain_invalid');
  expect(core.logs(100).join()).toContain('history_chain_invalid');
});

test('trusted profile resolution follows stock root and normalizes names', () => {
  expect(hermesProfileHome('Default', { HERMES_HOME: join(dir, 'custom') }, dir)).toBe(join(dir, 'custom'));
  expect(hermesProfileHome('Work', { HERMES_HOME: join(dir, 'custom', 'profiles', 'x') }, dir)).toBe(join(dir, 'custom', 'profiles', 'work'));
  expect(hermesProfileHome('work', { HERMES_HOME: join(dir, '.hermes', 'profiles', 'x') }, dir)).toBe(join(dir, '.hermes', 'profiles', 'work'));
});

test('custom home below the native home never reads the parent profile database', () => {
  const native = join(dir, '.hermes'), home = join(native, 'alice');
  mkdirSync(home, { recursive: true });
  const schema = readFileSync(join(import.meta.dir, '../fixtures/hermes-history.sql'), 'utf8');
  for (const [directory, id] of [[native, 'parent-private'], [home, 'alice-only']] as const) {
    const fixture = new Database(join(directory, 'state.db'));
    try { fixture.exec(schema); fixture.query('INSERT INTO sessions(id,source,started_at) VALUES(?,?,?)').run(id, 'telegram', 100); }
    finally { fixture.close(); }
  }
  const selected = hermesProfileHome('default', { HERMES_HOME: home }, dir);
  expect(selected).toBe(home);
  const source = new HermesHistorySource(hermesStatePath('default', { HERMES_HOME: home }, dir));
  try { expect(source.inventory(new Set()).map(s => s.descriptor.session)).toEqual(['alice-only']); }
  finally { source.close(); }
});

const stockPython = process.env.UNBOUND_E2E_HERMES_PYTHON ?? join(homedir(), 'hermes-venv/bin/python');
const stockSource = process.env.UNBOUND_E2E_HERMES_SRC ?? join(homedir(), 'src/hermes-agent');
test.skipIf(!existsSync(stockPython) || !existsSync(stockSource))('profile paths match stock resolve_profile_env on the same inputs', () => {
  const cases = [
    { profile: 'default', home: '' },
    { profile: 'Default', home: join(dir, '.hermes', 'alice') },
    { profile: 'Work', home: join(dir, '.hermes', 'alice') },
    { profile: 'default', home: join(dir, 'custom') },
    { profile: 'work', home: join(dir, 'custom', 'profiles', 'alice') },
    { profile: 'default', home: join(dir, '.hermes', 'profiles', 'alice') },
    { profile: 'work', home: join(dir, '.hermes', 'profiles', 'alice', 'nested') },
    { profile: 'default', home: join(dir, 'custom') + '/profiles/alice/.' },
    { profile: 'default', home: join(dir, '.hermes') + '/alias/../alice' },
    { profile: 'default', home: '//owner/.hermes/alice' },
    { profile: '../escape', home: join(dir, 'custom') },
    { profile: 'root', home: join(dir, 'custom') },
  ];
  for (const root of [join(dir, '.hermes', 'alice'), join(dir, 'custom'), join(dir, '.hermes', 'profiles', 'alice', 'nested')]) {
    const home = join(root, 'profiles', 'work');
    mkdirSync(home, { recursive: true });
    writeFileSync(join(home, 'config.yaml'), '');
  }
  // Run stock unchanged against fixture homes. No Python bytecode or data is
  // written to the upstream checkout or the owner's real home.
  const python = Bun.spawnSync([stockPython, '-B', '-c', `
import json, os, sys
from hermes_cli.profiles import resolve_profile_env
cases = json.loads(sys.argv[1])
results = []
for case in cases:
    os.environ['HERMES_HOME'] = case['home']
    try:
        results.append(resolve_profile_env(case['profile']))
    except ValueError:
        results.append(None)
print(json.dumps(results))
`, JSON.stringify(cases)], { cwd: dir, env: { PATH: process.env.PATH!, HOME: dir, TMPDIR: dir, XDG_CONFIG_HOME: dir, XDG_CACHE_HOME: dir, PYTHONPATH: stockSource, PYTHONDONTWRITEBYTECODE: '1' } });
  expect(python.exitCode).toBe(0);
  const expected: (string | null)[] = JSON.parse(python.stdout.toString());
  cases.forEach((input, i) => {
    const resolve = () => hermesProfileHome(input.profile, { HERMES_HOME: input.home }, dir);
    if (expected[i] === null) expect(resolve).toThrow('history_profile_invalid');
    else expect(resolve()).toBe(expected[i]!);
  });
});

test('invalid and reserved profile selectors cannot escape the chosen home', () => {
  for (const name of ['../escape', 'a/b', '..', '', 'root', 'hermes', 'tmp']) {
    expect(() => hermesStatePath(name, { HERMES_HOME: dir }, dir)).toThrow('history_profile_invalid');
  }
});

test('inventory cap, missing session and bad input report distinct safe codes', () => {
  session('s');
  expect(() => begin('missing')).toThrow('history_session_unavailable');
  expect(() => call({ command: ['begin'], job, session: 's' })).toThrow('invalid_shape');
  db.exec("WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<10000) INSERT INTO sessions(id,source,started_at) SELECT 'bulk-'||x,'telegram',1 FROM n");
  expect(() => call({ command: 'list', after: '', limit: 20 })).toThrow('history_inventory_limit');
  for (const code of ['history_session_unavailable', 'invalid_shape', 'history_inventory_limit']) expect(core.logs(100).join()).toContain(code);
});

test('storage refusal rolls back begin; filesystem errors expose no private path', () => {
  session('s'); store.destroy(); store = new E2EStore(core.db, new Uint8Array(32).fill(9), 16);
  imports = new HistoryImports(core, store, binding, () => new HermesHistorySource(path));
  expect(() => begin()).toThrow('storage_overflow');
  expect(store.get(binding, 'history_job', job)).toBeNull();
  expect(core.logs(100).join()).toContain('storage_overflow');
  imports = new HistoryImports(core, store, binding, () => new HermesHistorySource(join(dir, 'private-canary-missing.db')));
  expect(() => call({ command: 'list', after: '', limit: 20 })).toThrow('history_source_unavailable');
  expect(core.logs(100).join()).not.toContain('private-canary');
  expect(core.logs(100).join()).not.toContain(dir);
});

test('job receipts belong to one binding even for the same endpoint', () => {
  session('s'); begin();
  const second = core.createBinding('work').binding.id;
  const other = new HistoryImports(core, store, second, () => new HermesHistorySource(path));
  expect(() => other.handle(owner, { command: 'page', job, cursor: { after: 0, offset: 0 } })).toThrow('history_job_unavailable');
  const b: any = other.handle(owner, { command: 'begin', job, session: 's' });
  expect(b.session.conversation).not.toBe(begin().session.conversation);
});


test('stock sentinel decoding preserves literal JSON, escaped markers and malformed markers', () => {
  session('s');
  const values = ['["literal","JSON"]', '\0json:' + JSON.stringify('\0json:literal'), '\0json:broken'];
  for (const value of values) message('s', value);
  begin();
  const p = page();
  expect(p.events.map((e: any) => e.text)).toEqual([values[0], '\0json:literal', values[2]]);
  expect(core.logs(100).join()).toContain('history_literal_text');
});

test('withdrawn and model-only rows stay private; compacted originals remain history', () => {
  session('s'); message('s', 'visible'); message('s', 'private-canary-withdrawn'); message('s', 'private-canary-model'); message('s', 'compacted');
  db.exec("UPDATE messages SET active=0,compacted=0 WHERE content='private-canary-withdrawn'; UPDATE messages SET display_metadata='{\"model_only\":true}' WHERE content='private-canary-model'; UPDATE messages SET active=0,compacted=1 WHERE content='compacted'");
  begin(); expect(page().events.map((e: any) => e.text)).toEqual(['visible', 'compacted']);
});

test('stock message UID and legacy aliases survive later compression copies', () => {
  session('s'); message('s', 'stable'); message('s', 'legacy');
  db.exec("UPDATE messages SET message_uid='fixture-uid' WHERE content='stable'");
  begin(); const first = page();
  db.exec('UPDATE messages SET active=0,compacted=0');
  message('s', 'stable'); message('s', 'legacy');
  db.exec("UPDATE messages SET message_uid='fixture-uid' WHERE id=3");
  const secondJob = 'e'.repeat(32);
  call({ command: 'begin', job: secondJob, session: 's' });
  const again = call({ command: 'page', job: secondJob, cursor: { after: 0, offset: 0 } });
  expect(again.events.map((e: any) => e.message)).toEqual(first.events.map((e: any) => e.message));
});
