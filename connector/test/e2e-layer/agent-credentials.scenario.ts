// SPDX-License-Identifier: MIT
import { runtimeStateWriter } from '../helpers/runtime-state';
import { stockHermesEntryPoint, stockHermesTest as nativeStockTest } from '../helpers/stock-hermes';
import { afterEach as nativeAfterEach, beforeEach as nativeBeforeEach, expect, setDefaultTimeout, spyOn, test as nativeTest } from 'bun:test';
import { mkdirSync, mkdtempSync, writeFileSync, readFileSync, rmSync, existsSync, statSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { tmpdir } from 'node:os';
import { kill } from 'node:process';
import { DeliveryStore } from '../../src/core/store';
import { E2EStore } from '../../src/e2e/store';
import { createIdentity } from '../../src/e2e/pairing';
import { C, hex, sha, sign, random } from '../../src/e2e/crypto';
import { domain, signList, buildEnvelope, newHeader, openEnvelope } from '../../src/e2e/wire';
import { AgentCredentials } from '../../src/e2e/agent-credentials';
import { HermesCredentialsProcess, type CredentialsProcess, type OAuthProcess } from '../../src/core/hermes-credentials-process';
import { E2EAppTransport, type SecureAppPort } from '../../src/e2e/transport';
import { credentialsHelper } from '../../src/core/hermes-credentials-helper';
import { validateCredentialRequest, validateCredentialResult } from '../../../protocol/reference/ts/agent-credentials';

export const credentialGroups = ['a', 'b', 'c', 'd', 'e', 'f', 'g', 'h'] as const;
export type CredentialGroup = typeof credentialGroups[number];
export function credentialGroup(name: string): CredentialGroup {
  let hash = 0;
  for (const byte of new TextEncoder().encode(name)) hash = (Math.imul(hash, 31) + byte) >>> 0;
  return credentialGroups[hash % credentialGroups.length]!;
}

// Inventory mode evaluates the original registration loops, never case bodies.
// Runtime registration includes only this group's cases; no skipped cases.
export function credentialScenario(group: CredentialGroup | 'all', inventoryOnly = false): string[] {
  if (group !== 'all' && !credentialGroups.includes(group)) throw Error('credential_group_unknown');
  const names: string[] = [];
  const selected = (name: string) => {
    if (group !== 'all' && credentialGroup(name) !== group) return false;
    names.push(name); return true;
  };
  const test = ((...args: Parameters<typeof nativeTest>) => {
    if (selected(args[0]) && !inventoryOnly) return nativeTest(...args);
  }) as typeof nativeTest;
  const stockHermesTest: typeof nativeStockTest = (...args) => {
    if (selected(args[0]) && !inventoryOnly) nativeStockTest(...args);
  };
  const beforeEach: typeof nativeBeforeEach = (...args) => { if (!inventoryOnly) nativeBeforeEach(...args); };
  const afterEach: typeof nativeAfterEach = (...args) => { if (!inventoryOnly) nativeAfterEach(...args); };
  const register = () => {
// Stock Python/process-recovery integration measured up to 12.2 s with 14 busy
// loops here; CI sibling cases reached 24 s. Retain the stock tests' existing
// 60 s budget (>2x margin) for this file and explicitly for both hooks: Bun's
// per-test overrides do not raise the hooks' independent 5 s default.
const credentialsTestTimeoutMs = 60_000;
setDefaultTimeout(credentialsTestTimeoutMs);

let dir: string, core: DeliveryStore, store: E2EStore, binding: string, service: AgentCredentials;
const owner = createIdentity(true), stranger = createIdentity(true), connector = createIdentity();
// Held command clocks still need an owner that cancels/joins children when Bun
// times out a case without unwinding its pending async body.
const heldStockCommands = new Set<HermesCredentialsProcess>();
function ownHeldCommand(child: HermesCredentialsProcess) { heldStockCommands.add(child); return child; }
let writes: number, restarts: number, now: number;
let process: CredentialsProcess;
const provider = { provider: 'openrouter', auth_types: ['api_key'] as ('api_key' | 'oauth')[], remote_oauth: false, oauth_unavailable_code: null };
beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), 'connector-credentials-'));
  core = new DeliveryStore(join(dir, 'connector')); binding = core.createBinding('default').binding.id;
  store = new E2EStore(core.db, new Uint8Array(32).fill(17));
  const body = { v: 1 as const, binding, epoch: 1, owner_key: hex(owner.device.sign_key ? Buffer.from(owner.device.sign_key, 'hex') : new Uint8Array()), previous: '00'.repeat(32), connector: connector.device, devices: [owner.device] };
  // Store/list authority is tested separately by the signed transport suites.
  store.install(signList(body, 'owner', owner.signing), owner.device.sign_key);
  writes = 0; restarts = 0; now = Date.now();
  process = {
    providers: async () => [provider, { provider: 'nous', auth_types: ['oauth'], remote_oauth: true, oauth_unavailable_code: null }],
    status: async () => ({ command: 'status', providers: writes ? [{ provider: 'openrouter', auth: 'api_key' }] : [], default_provider: null, default_model: null }),
    verify: async () => ({ command: 'verify', state: 'verified', provider: 'openrouter', model: 'representative/model' }),
    setKey: async () => { writes++; }, setDefault: async () => {}, remove: async () => { writes--; }, prepareRestart: async () => {}, restart: async () => { restarts++; },
    oauth: () => { throw Error('credentials_hermes_failed'); },
  };
  service = new AgentCredentials(core, store, binding, process, () => now);
}, credentialsTestTimeoutMs);
afterEach(async () => {
  await Promise.all([...heldStockCommands].map(child => child.close()));
  heldStockCommands.clear();
  const record = join(dir, 'profile/restart.json');
  if (existsSync(record)) {
    const { group } = JSON.parse(readFileSync(record, 'utf8'));
    try { kill(-group, 'SIGKILL'); } catch (error) { if ((error as NodeJS.ErrnoException).code !== 'ESRCH') throw error; }
  }
  await service.close(); store.destroy(); core.close(); rmSync(dir, { recursive: true, force: true }); }, credentialsTestTimeoutMs);
const id = () => hex(random(16));
function call(r: unknown, request = id(), sender = owner.device.id) { return service.handle(sender, request, r); }
const setKey = { command: 'set_api_key', provider: 'openrouter', key: 'KEY-CANARY-do-not-log', makeDefault: true };

test('credential fixtures stay under the OS temporary directory', () => {
  expect(dirname(dir)).toBe(tmpdir());
});

test('restart timeout remains UNKNOWN and status never claims a completed restart', async () => {
  process.restart = async () => { throw Error('credentials_timed_out'); };
  const request = id();
  await expect(call({ command: 'set_default', provider: 'openrouter', model: 'chosen/model' }, request)).rejects.toThrow('credentials_outcome_unknown');
  const status = await call({ command: 'status', action_id: request });
  expect(status.action).toEqual({ state: 'unknown', result: null, code: null });
  expect(core.logs(100).join()).toContain('credentials_restart_timed_out');
});

test('shared TS vectors validate exactly', async () => {
  const vectors = await Bun.file(new URL('../../../protocol/vectors/agent-credentials-v1.json', import.meta.url)).json();
  for (const [name, validate] of [['requests', validateCredentialRequest], ['results', validateCredentialResult]] as const) {
    for (const v of vectors[name].positive) expect(() => validate(v)).not.toThrow();
    for (const v of vectors[name].negative) expect(() => validate(v)).toThrow();
  }
});
test('unauthorized and non-admin devices never reach stock Hermes; failures have fixed logs', async () => {
  await expect(call(setKey, id(), stranger.device.id)).rejects.toThrow('credentials_unauthorized_device');
  const list = store.get<any>(binding, 'list'); list.body.devices[0].admin = false; store.put(binding, 'list', 'current', list);
  await expect(call(setKey)).rejects.toThrow('credentials_unauthorized_device');
  expect(writes).toBe(0); expect(core.logs(100).join()).toContain('credentials_operation_failed');
  expect(core.logs(100).join()).not.toContain(setKey.key);
});
test('idempotency, conflict, crash-before-receipt and restart failure never write twice', async () => {
  const request = id();
  const result = await call(setKey, request); expect(result).toEqual({ command: 'set_api_key', state: 'ok' });
  expect(await call(setKey, request)).toEqual(result); expect(writes).toBe(1); expect(restarts).toBe(1);
  await expect(call({ ...setKey, key: 'different' }, request)).rejects.toThrow('credentials_idempotency_conflict');
  const unknown = id(); process.restart = async () => { throw Error('credentials_timed_out'); };
  await expect(call(setKey, unknown)).rejects.toThrow('credentials_outcome_unknown');
  await expect(call(setKey, unknown)).rejects.toThrow('credentials_outcome_unknown'); expect(writes).toBe(2);
  const interrupted = id();
  store.put(binding, 'credentials_receipt', `${owner.device.id}_${interrupted}`, { fingerprint: store.fingerprint(setKey), state: 'started' });
  await expect(call(setKey, interrupted)).rejects.toThrow('credentials_outcome_unknown');
  expect(JSON.stringify(store.entries(binding, 'credentials_receipt'))).not.toContain(setKey.key);
  expect(core.logs(100).join()).not.toContain(setKey.key); expect(core.logs(100).join()).toContain('credentials_restart_timed_out');
  expect(core.logs(100).join()).toContain('credentials_outcome_unknown');
});
test('rate budget persists and exact retries cost no new mutation; invalid/unsupported requests are logged', async () => {
  await expect(call({ ...setKey, provider: '../escape' })).rejects.toThrow('credentials_invalid_shape');
  await expect(call({ ...setKey, provider: 'unknown' })).rejects.toThrow('credentials_unsupported_provider');
  for (let i = 0; i < 29; i++) await call({ command: 'status' });
  await expect(call({ command: 'status' })).rejects.toThrow('credentials_rate_limited');
  now += 60000; expect((await call({ command: 'status' })).providers).toEqual([]);
  expect(core.logs(100).join()).toContain('credentials_operation_failed');
});
test('epoch/owner is checked again after provider discovery before a key write', async () => {
  process.providers = async () => { const list = store.get<any>(binding, 'list'); list.body.devices = []; store.put(binding, 'list', 'current', list); return [provider]; };
  await expect(call(setKey)).rejects.toThrow('credentials_unauthorized_device'); expect(writes).toBe(0);
});
test('volatile OAuth session is endpoint-bound, cancelled and lost on connector restart', async () => {
  let reject!: (e: Error) => void;
  process.oauth = () => ({ challenge: Promise.resolve({ verification_uri: 'https://example.test/device', user_code: 'ABCD', expires_in: 30 }), done: new Promise((_, r) => { reject = r; }), cancel: async () => { reject(Error('credentials_cancelled')); } });
  const first = await call({ command: 'oauth_start', provider: 'nous' });
  expect((await call({ command: 'oauth_poll', session: first.session })).state).toBe('pending');
  await expect(call({ command: 'oauth_poll', session: first.session }, id(), stranger.device.id)).rejects.toThrow('credentials_unauthorized_device');
  expect((await call({ command: 'oauth_cancel', session: first.session })).state).toBe('cancelled');
  expect((await call({ command: 'oauth_poll', session: first.session })).code).toBe('credentials_cancelled');
  await service.close();
  const saved = { owner: owner.device.id, epoch: 1, state: 'pending', expires: now + 30000, code: null };
  store.put(binding, 'credentials_session', 'f'.repeat(32), saved);
  service = new AgentCredentials(core, store, binding, process, () => now);
  expect((await call({ command: 'oauth_poll', session: 'f'.repeat(32) })).code).toBe('credentials_session_lost');
});
test('credential plaintext is absent from the persisted inbox and restored only from E2E ciphertext', () => {
  const ownerKey = owner.device.sign_key;
  const body = { v: 1 as const, binding, epoch: 1, owner_key: ownerKey, previous: '00'.repeat(32), connector: connector.device, devices: [owner.device] };
  const list = signList(body, 'owner', owner.signing);
  store.put(binding, 'list', 'current', list);
  const payload = { kind: 'app_v3', operation: 'agent_credentials_v1', request_id: id(), scope: null, body: setKey, preview: null };
  const envelope = buildEnvelope(newHeader(list, owner.device.id, 1, payload), payload, list, owner.signing);
  store.receive(envelope, connector);
  expect(JSON.stringify(store.entries(binding, 'inbox'))).not.toContain(setKey.key);
  expect(store.credentialPayload(binding, owner.device.id, 1, 1, connector).body.key).toBe(setKey.key);
});

function runner(extraEnv: Record<string, string> = {}) {
  const binary = join(dir, 'hermes');
  writeFileSync(binary, `#!/usr/bin/env python3
import json,os,sys,time
from pathlib import Path
${runtimeStateWriter}
home=Path(os.environ["HERMES_HOME"])
p=home/"cli.json"
p.parent.mkdir(parents=True,exist_ok=True)
v=json.loads(p.read_text()) if p.exists() else []
v.append(sys.argv[1:]); p.write_text(json.dumps(v))
if sys.argv[-2:] == ['gateway','restart']:
    state={'pid':os.getpid(),'group':os.getpgrp(),'session':os.getsid(0),
        'gateway_state':'starting' if os.environ.get('CREDENTIALS_TEST_NOT_READY') else 'running'}
    write_runtime_state(home/'restart.json', state)
    print('PRIVATE-STDOUT'*10000, flush=True)
    while True: time.sleep(1)
print('PRIVATE-STDOUT')
`, { mode: 0o700 });
  const prefix = readFileSync(new URL('../fixtures/fake-hermes-api.py', import.meta.url), 'utf8');
  return new HermesCredentialsProcess('default', { hermes: binary, python: '/usr/bin/python3', env: { ...Bun.env, HERMES_HOME: join(dir, 'profile'), ...extraEnv }, readinessTimeoutMs: 600, log: code => core.log(code), helper: prefix + '\n' + credentialsHelper });
}
test('fake hermes binary: keys use stdin, private file modes, config/logout/restart use bound profile', async () => {
  const runnerProcess = runner();
  await runnerProcess.setKey(setKey as any);
  const auth = readFileSync(join(dir, 'profile/auth.json'), 'utf8'); expect(auth).toContain(setKey.key);
  expect(statSync(join(dir, 'profile/auth.json')).mode & 0o777).toBe(0o600);
  const status = await runnerProcess.status();
  expect(status.providers).toContainEqual({ provider: 'openrouter', auth: 'api_key' }); expect(JSON.stringify(status)).not.toContain(setKey.key);
  await runnerProcess.setDefault('openrouter', 'test/model'); await runnerProcess.setDefault('gemini'); await runnerProcess.remove('openrouter'); await runnerProcess.prepareRestart(); await runnerProcess.restart();
  const argv = JSON.parse(readFileSync(join(dir, 'profile/cli.json'), 'utf8'));
  expect(JSON.parse(readFileSync(join(dir, 'profile/config.json'), 'utf8')).model).toEqual({ provider: 'gemini', default: 'stock/default-gemini' });
  expect(argv).toContainEqual(['--profile', 'default', 'gateway', 'restart']); expect(JSON.stringify(argv)).not.toContain(setKey.key);
});
for (const provider of ['nous', 'openai-codex', 'xai-oauth', 'minimax-oauth']) {
  test(`structured stock ${provider} challenge, private commit gate and no token echo`, async () => {
    const runnerProcess = runner(); let admissions = 0;
    const proc = runnerProcess.oauth(provider, () => { admissions++; });
    const challenge = await proc.challenge;
    expect(challenge.user_code).toBe('ABCD-EFGH'); expect(challenge.verification_uri.startsWith('https://')).toBe(true);
    await proc.done; expect(admissions).toBe(1);
    expect(JSON.stringify(challenge)).not.toContain('FAKE-PRIVATE-TOKEN'); expect(existsSync(join(dir, 'profile/auth.json'))).toBe(true);
  });
}
test('helper commit refusal never writes stock credentials', async () => {
  const runnerProcess = runner(); const proc = runnerProcess.oauth('nous', () => { throw Error('credentials_unauthorized_device'); });
  await proc.challenge; await expect(proc.done).rejects.toThrow('credentials_unauthorized_device');
  expect(existsSync(join(dir, 'profile/auth.json'))).toBe(false);
});
test('stock provider discovery reports every OAuth gap rather than inventing a flow', async () => {
  const providers = await runner().providers();
  validateCredentialResult({ command: 'providers', providers });
  for (const p of ['anthropic', 'qwen-oauth', 'copilot', 'openrouter']) expect(providers.find(r => r.provider === p)?.remote_oauth).toBe(false);
});

test('signed E2E transport routes owner credentials, rejects a forged scope and replays no effects', async () => {
  const mailbox: any = { send: async () => {}, close: async () => {} };
  const transport = new E2EAppTransport(store, binding, connector, mailbox, code => core.log(code), { credentials: service });
  const deviceId = crypto.randomUUID(), deviceGeneration = crypto.randomUUID();
  const port = {
    register: () => ({ deviceId, deviceGeneration }),
    profile: () => ({ deviceId, deviceGeneration, capabilityRevision: 1, capabilities: [] }),
    authorize: () => {},
  } as unknown as SecureAppPort;
  transport.attach(port); const scope = transport.enrollScope(owner.device.id);
  let sequence = 0;
  const send = async (body: any, request = id(), fence = scope) => {
    const payload = { kind: 'app_v3', operation: 'agent_credentials_v1', request_id: request, scope: fence, body, preview: null };
    const list = store.list(binding), e = buildEnvelope(newHeader(list, owner.device.id, ++sequence, payload), payload, list, owner.signing);
    await transport.receive(e);
    const result = store.outgoing(binding, connector.device.id).map(e => openEnvelope(e, owner.device.id, owner.encryption, list)).find(p => p.request_id === request);
    return { e, result };
  };
  const first = await send(setKey); expect(first.result.operation).toBe('agent_credentials_v1_result');
  await transport.receive(first.e); expect(writes).toBe(1);
  const rejected = await send(setKey, id(), { ...scope, capabilityRevision: 99 });
  expect(rejected.result.body.code).toBe('forbidden'); expect(writes).toBe(1);
  expect(JSON.stringify(store.entries(binding, 'inbox'))).not.toContain(setKey.key);
  expect(core.logs(100).join()).not.toContain(setKey.key); await transport.close();
});

test('captured source fixtures cover every subscription method and its real boundary', async () => {
  const fixture = await Bun.file(new URL('../fixtures/hermes-oauth-v0222.json', import.meta.url)).json();
  const discovered = await runner().providers();
  expect(fixture.stock_commit).toBe('d923a5eb487a17c0a68801bba9ef0f56c81040a8');
  for (const row of fixture.providers) {
    const p = discovered.find(p => p.provider === row.provider)!;
    expect(p.remote_oauth).toBe(row.remote_oauth);
    if (!row.remote_oauth) { expect(p.oauth_unavailable_code).toBe(row.code); continue; }
    expect(row.source_excerpt).toContain(row.symbol);
    expect(row.captured_stdout).toContain(row.user_code);
    const proc = runner().oauth(row.provider, () => {});
    expect((await proc.challenge).user_code).toBe(row.user_code);
    await proc.done;
  }
});

test('OAuth expiry, owner revocation at commit and cancellation after admission remain honest', async () => {
  let commit!: () => void, complete!: () => void, reject!: (error: Error) => void;
  process.oauth = (_p, authorize) => {
    commit = authorize;
    return { challenge: Promise.resolve({ verification_uri: 'https://example.test/device', user_code: 'ABCD', expires_in: 1 }), done: new Promise<void>((resolve, fail) => { complete = resolve; reject = fail; }), cancel: async () => { reject(Error('credentials_cancelled')); } };
  };
  const expired = await call({ command: 'oauth_start', provider: 'nous' });
  now += 1001;
  expect((await call({ command: 'oauth_poll', session: expired.session })).code).toBe('credentials_oauth_expired');
  expect(core.logs(100).join()).toContain('credentials_oauth_timed_out');
  const revoked = await call({ command: 'oauth_start', provider: 'nous' });
  const list = store.get<any>(binding, 'list'); list.body.epoch++; store.put(binding, 'list', 'current', list);
  expect(commit).toThrow('credentials_unauthorized_device');
  expect((await call({ command: 'oauth_poll', session: revoked.session })).code).toBe('credentials_session_lost');
  const final = await call({ command: 'oauth_start', provider: 'nous' }); commit();
  const cancel = call({ command: 'oauth_cancel', session: final.session });
  complete();
  expect((await cancel).state).toBe('ok'); expect(restarts).toBe(1);
});

test('binding erasure retires OAuth children without recreating deleted credential state', async () => {
  let reject!: (error: Error) => void, cancelled = 0;
  process.oauth = () => ({ challenge: Promise.resolve({ verification_uri: 'https://example.test/device', user_code: 'ABCD', expires_in: 60 }), done: new Promise<void>((_, fail) => { reject = fail; }), cancel: async () => { cancelled++; reject(Error('credentials_cancelled')); } });
  const started = await call({ command: 'oauth_start', provider: 'nous' });
  store.remove(binding, 'credentials_session', started.session); store.remove(binding, 'list', 'current');
  await service.close(); expect(cancelled).toBe(1);
  expect(store.get(binding, 'credentials_session', started.session)).toBeNull();
  await expect(call({ command: 'status' })).rejects.toThrow('credentials_unauthorized_device');
});

test('legacy profile labels cannot break the existing encrypted transport at construction', async () => {
  const other = core.createBinding('Legacy label with spaces').binding.id;
  const list = store.list(binding);
  store.install(signList({ ...list.body, binding: other }, 'owner', owner.signing), owner.device.sign_key);
  const isolated = new AgentCredentials(core, store, other);
  await expect(isolated.handle(owner.device.id, id(), { command: 'status' })).rejects.toThrow('credentials_hermes_failed');
  expect(core.logs(100).join()).toContain('credentials_operation_failed');
  await isolated.close();
});

test('MiniMax absolute millisecond expiry uses stock conversion instead of treating it as a TTL', async () => {
  const proc = runner({ CREDENTIALS_TEST_MINIMAX_ABSOLUTE: '1' }).oauth('minimax-oauth', () => {});
  const challenge = await proc.challenge;
  expect(challenge.expires_in).toBeGreaterThanOrEqual(40);
  expect(challenge.expires_in).toBeLessThanOrEqual(45);
  await proc.done;
});


test('manual replacement outlives its connector parent and the old 12-second kill deadline', async () => {
  const child = runner();
  const module = new URL('../../src/core/hermes-credentials-process.ts', import.meta.url).pathname;
  const source = `import { HermesCredentialsProcess } from ${JSON.stringify(module)};
const options = JSON.parse(await Bun.stdin.text());
const runner = new HermesCredentialsProcess('default', options);
await runner.prepareRestart(); await runner.restart();`;
  const parent = Bun.spawn([Bun.which('bun')!, '-e', source], { stdin: 'pipe', stdout: 'ignore', stderr: 'ignore' });
  parent.stdin.write(JSON.stringify({ ...child.options, env: { PATH: Bun.env.PATH, HERMES_HOME: child.env.HERMES_HOME } })); parent.stdin.end();
  const started = performance.now(); expect(await parent.exited).toBe(0);
  expect(performance.now() - started).toBeLessThan(3000);
  const state = JSON.parse(readFileSync(join(dir, 'profile/restart.json'), 'utf8'));
  expect(state.session).toBe(state.group);
  expect(state.pid).not.toBe(state.group);
  await Bun.sleep(12500);
  expect(() => kill(state.pid, 0)).not.toThrow();
  const log = readFileSync(join(dir, 'profile/logs/unbound-credentials-restart.log'), 'utf8');
  expect(log.length).toBeLessThan(256); expect(log).not.toContain('PRIVATE-STDOUT');
}, 20000);

test('supervised restart uses stock service dispatch without the manual CLI fallback', async () => {
  const child = runner({ CREDENTIALS_TEST_SUPERVISOR: 'systemd', PYTHONPATH: dir });
  // A local installed stock-module double is also visible to the detached worker.
  const moduleDir = join(dir, 'hermes_cli');
  const { mkdirSync } = await import('node:fs'); mkdirSync(moduleDir);
  writeFileSync(join(moduleDir, '__init__.py'), '');
  writeFileSync(join(moduleDir, 'gateway.py'), `import os,json,time
from pathlib import Path
${runtimeStateWriter}
def _service_call(kind, verb, system):
    p=Path(os.environ['HERMES_HOME'])
    (p/'service.json').write_text(json.dumps([kind,verb,system]))
    write_runtime_state(p/'restart.json', {'pid':os.getpid(),'group':os.getpgrp(),'gateway_state':'running'})
    while True: time.sleep(1)
`);
  await child.prepareRestart(); await child.restart();
  expect(JSON.parse(readFileSync(join(dir, 'profile/service.json'), 'utf8'))).toEqual(['systemd', 'restart', false]);
  expect(existsSync(join(dir, 'profile/cli.json'))).toBe(false);
  expect(core.logs(100).join()).toContain('credentials_restart_path_systemd');
});

test('readiness timeout stays UNKNOWN, logs timeout, and never kills the replacement or retries writes', async () => {
  const child = runner({ CREDENTIALS_TEST_NOT_READY: '1' });
  process.prepareRestart = () => child.prepareRestart(); process.restart = () => child.restart();
  const request = id();
  await expect(call(setKey, request)).rejects.toThrow('credentials_outcome_unknown');
  await expect(call(setKey, request)).rejects.toThrow('credentials_outcome_unknown'); expect(writes).toBe(1);
  const state = JSON.parse(readFileSync(join(dir, 'profile/restart.json'), 'utf8'));
  expect(() => kill(state.pid, 0)).not.toThrow();
  expect(core.logs(100).join()).toContain('credentials_restart_timed_out');
  expect(core.logs(100).join()).toContain('credentials_outcome_unknown');
});

test('restart path is detected before any key, removal, default or OAuth write', async () => {
  process.prepareRestart = async () => { throw Error('credentials_hermes_failed'); };
  for (const request of [setKey, { command: 'remove', provider: 'openrouter' }, { command: 'set_default', provider: 'openrouter' }, { command: 'oauth_start', provider: 'nous' }]) {
    await expect(call(request)).rejects.toThrow('credentials_hermes_failed');
  }
  expect(writes).toBe(0); expect(restarts).toBe(0);
  expect(core.logs(100).join()).toContain('credentials_operation_failed');
});

test('OAuth reports a saved credential with unconfirmed restart as a typed failure', async () => {
  let complete!: () => void;
  process.oauth = (_provider, authorize) => {
    authorize();
    return { challenge: Promise.resolve({ verification_uri: 'https://example.test/device', user_code: 'ABCD', expires_in: 30 }), done: new Promise<void>(resolve => { complete = resolve; }), cancel: async () => {} };
  };
  process.restart = async () => { throw Error('credentials_timed_out'); };
  const started = await call({ command: 'oauth_start', provider: 'nous' }); complete();
  for (let i = 0; i < 20; i++) {
    const result = await call({ command: 'oauth_poll', session: started.session });
    if (result.state === 'pending') { await Bun.sleep(1); continue; }
    expect(result.state).toBe('failed'); expect(result.code).toBe('credentials_outcome_unknown');
    expect(core.logs(100).join()).toContain('credentials_restart_timed_out'); return;
  }
  throw Error('OAuth did not settle');
});

stockHermesTest('stock venv expands config references but status never returns their values', async ({ python, upstream }) => {
  expect(existsSync(python)).toBe(true);
  const { mkdirSync } = await import('node:fs'); const home = join(dir, 'stock'); mkdirSync(home);
  writeFileSync(join(home, 'config.yaml'), 'model:\n  provider: "${CREDENTIALS_TEST_PROVIDER}"\n  default: "${CREDENTIALS_TEST_SECRET}"\n');
  const env = { PATH: Bun.env.PATH, HOME: home, HERMES_HOME: home, PYTHONPATH: upstream, PYTHONDONTWRITEBYTECODE: '1', CREDENTIALS_TEST_PROVIDER: 'openrouter', CREDENTIALS_TEST_SECRET: 'FAKE-ENV-SECRET' };
  const expanded = Bun.spawn([python, '-c', "from hermes_cli.config import load_config_readonly; import json; print(json.dumps(load_config_readonly()['model']))"], { env, stdout: 'pipe', stderr: 'ignore' });
  const loaded = await new Response(expanded.stdout).text(); expect(await expanded.exited).toBe(0);
  expect(loaded).toContain('FAKE-ENV-SECRET');
  const stock = new HermesCredentialsProcess('default', { hermes: stockHermesEntryPoint(home, python), python, env });
  const status = await stock.status();
  expect(status.default_model).toBeNull(); expect(status.default_provider).toBeNull();
  expect(JSON.stringify(status)).not.toContain('FAKE-ENV-SECRET');
});


test('a lost reply retried with the same ID reuses its receipt and adds no stock credential row or restart', async () => {
  const child = runner();
  service = new AgentCredentials(core, store, binding, child, () => now);
  const request = id(); const first = await call(setKey, request);
  expect(await call(setKey, request)).toEqual(first);
  const auth = JSON.parse(readFileSync(join(dir, 'profile/auth.json'), 'utf8'));
  expect(auth.credential_pool.openrouter).toHaveLength(1);
  const cli = JSON.parse(readFileSync(join(dir, 'profile/cli.json'), 'utf8'));
  expect(cli.filter((args: string[]) => args.includes('restart'))).toHaveLength(1);
});


test('one-click custom systemd service uses the stock external-supervisor hand-back', async () => {
  const child = runner({ CREDENTIALS_TEST_EXTERNAL: '1', PYTHONPATH: dir });
  const { mkdirSync } = await import('node:fs'); const moduleDir = join(dir, 'hermes_cli'); mkdirSync(moduleDir);
  writeFileSync(join(moduleDir, '__init__.py'), '');
  writeFileSync(join(moduleDir, 'gateway_supervised_restart.py'), `import os,json,time
from pathlib import Path
${runtimeStateWriter}
def restart_externally_supervised_gateway(old_pid):
    p=Path(os.environ['HERMES_HOME'])
    (p/'service.json').write_text(json.dumps(['external',old_pid]))
    write_runtime_state(p/'restart.json', {'pid':os.getpid(),'group':os.getpgrp(),'gateway_state':'running'})
    while True: time.sleep(1)
`);
  await child.prepareRestart(); await child.restart();
  expect(JSON.parse(readFileSync(join(dir, 'profile/service.json'), 'utf8'))).toEqual(['external', 12345]);
  expect(existsSync(join(dir, 'profile/cli.json'))).toBe(false);
});


test('manual restart from a connector service uses a separate systemd scope', async () => {
  const { mkdirSync } = await import('node:fs'); const bin = join(dir, 'bin'); mkdirSync(bin);
  writeFileSync(join(bin, 'systemctl'), '#!/usr/bin/python3\nimport sys\nsys.exit(0)\n', { mode: 0o700 });
  writeFileSync(join(bin, 'systemd-run'), `#!/usr/bin/python3
import os,sys,json
from pathlib import Path
args=sys.argv[1:]
(Path(os.environ['HERMES_HOME'])/'scope.json').write_text(json.dumps(args[:args.index('--')]))
args=args[args.index('--')+1:]; os.execv(args[0],args)
`, { mode: 0o700 });
  const child = runner({ CREDENTIALS_TEST_CGROUP: '1', PATH: bin + ':/usr/bin:/bin' });
  await child.prepareRestart(); await child.restart();
  expect(JSON.parse(readFileSync(join(dir, 'profile/scope.json'), 'utf8'))).toEqual(['--user', '--scope', '--collect', '--quiet']);
  expect(core.logs(100).join()).toContain('credentials_restart_path_manual');
  expect(core.logs(100).join()).toContain('credentials_restart_scope_enabled');
  const state = JSON.parse(readFileSync(join(dir, 'profile/restart.json'), 'utf8'));
  expect(() => kill(state.pid, 0)).not.toThrow();
});

test('a connector service without a usable scope fails before changing credentials', async () => {
  const { mkdirSync } = await import('node:fs'); const bin = join(dir, 'bin'); mkdirSync(bin);
  writeFileSync(join(bin, 'systemctl'), '#!/usr/bin/python3\nimport sys\nsys.exit(1)\n', { mode: 0o700 });
  const child = runner({ CREDENTIALS_TEST_CGROUP: '1', PATH: bin + ':/usr/bin:/bin' });
  process.prepareRestart = () => child.prepareRestart();
  await expect(call(setKey)).rejects.toThrow('credentials_restart_scope_unavailable');
  expect(writes).toBe(0); expect(restarts).toBe(0);
  expect(core.logs(100).join()).toContain('credentials_restart_scope_unavailable');
  expect(existsSync(join(dir, 'profile/cli.json'))).toBe(false);
  expect(core.logs(100).join()).toContain('credentials_operation_failed');
});


test('a changed restart path has a safe logged code and a receipted applied result', async () => {
  process.restart = async () => { throw Error('credentials_restart_path_changed'); };
  const request = id(); const result = await call(setKey, request);
  expect(result.state).toBe('applied_restart_failed');
  expect(await call(setKey, request)).toEqual(result); expect(writes).toBe(1);
  expect(core.logs(100).join()).toContain('credentials_restart_failed');
  expect(core.logs(100).join()).toContain('credentials_restart_path_changed');
});

test('status returns API-key and OAuth metadata, including stock OpenRouter PKCE source', async () => {
  const child = runner();
  await child.setKey(setKey as any);
  const path = join(dir, 'profile/auth.json');
  const value = JSON.parse(readFileSync(path, 'utf8'));
  value.credential_pool['openai-codex'] = [{ auth_type: 'oauth', source: 'manual:device_code', access_token: 'FAKE-PRIVATE-TOKEN' }];
  writeFileSync(path, JSON.stringify(value));
  expect((await child.status()).providers).toEqual([
    { provider: 'openai-codex', auth: 'oauth' }, { provider: 'openrouter', auth: 'api_key' },
  ]);
  value.credential_pool.openrouter.push({ auth_type: 'api_key', source: 'manual:openrouter_pkce', access_token: 'FAKE-PRIVATE-TOKEN' });
  writeFileSync(path, JSON.stringify(value));
  const status = await child.status();
  expect(status.providers).toContainEqual({ provider: 'openrouter', auth: 'oauth' });
  expect(JSON.stringify(status)).not.toContain('FAKE-PRIVATE-TOKEN');
  expect(JSON.stringify(status)).not.toContain('manual:');
});

test('status uses singleton auth metadata rather than the provider capability list', async () => {
  const child = runner(); await child.setKey(setKey as any);
  writeFileSync(join(dir, 'profile/auth.json'), JSON.stringify({ credential_pool: {}, providers: {
    openrouter: { api_key: 'FAKE-PRIVATE-TOKEN' },
    anthropic: { auth_type: 'api_key', access_token: 'FAKE-PRIVATE-TOKEN' },
    nous: { access_token: 'FAKE-PRIVATE-TOKEN' },
  } }));
  expect((await child.status()).providers).toEqual([
    { provider: 'anthropic', auth: 'api_key' },
    { provider: 'nous', auth: 'oauth' },
    { provider: 'openrouter', auth: 'api_key' },
  ]);
});

for (const outcome of ['rejected', 'forbidden', 'offline', 'timeout', 'server']) {
  test(`stock key validation ${outcome} never saves or restarts and logs a typed code`, async () => {
    const child = runner({ CREDENTIALS_TEST_VALIDATION: outcome });
    process.setKey = request => child.setKey(request);
    const code = ['rejected', 'forbidden'].includes(outcome) ? 'credentials_key_rejected' : outcome === 'server' ? 'credentials_validation_failed' : 'credentials_timed_out';
    const request = id();
    await expect(call(setKey, request)).rejects.toThrow(code);
    expect(existsSync(join(dir, 'profile/auth.json'))).toBe(false);
    expect(restarts).toBe(0);
    expect(core.logs(100).join()).toContain(code);
    expect(core.logs(100).join()).toContain(code === 'credentials_timed_out' ? 'credentials_operation_timed_out' : 'credentials_operation_failed');
    expect(core.logs(100).join()).not.toContain('PRIVATE-UPSTREAM-TEXT');
    if (code === 'credentials_key_rejected') {
      process.setKey = async () => { throw Error('must not validate again'); };
      await expect(call(setKey, request)).rejects.toThrow(code);
    }
  });
}

for (const [upstream, code] of [['access_denied', 'credentials_oauth_failed'], ['device_code_timeout', 'credentials_oauth_expired'], ['timeout', 'credentials_oauth_expired'], ['expired_token', 'credentials_oauth_expired']]) {
  test(`stock structured OAuth ${upstream} becomes ${code} without private prose`, async () => {
    const child = runner({ CREDENTIALS_TEST_OAUTH_ERROR: upstream!, CREDENTIALS_TEST_OAUTH_WRAP: '1' });
    process.oauth = (provider, authorize) => child.oauth(provider, authorize);
    await expect(call({ command: 'oauth_start', provider: 'nous' })).rejects.toThrow(code);
    expect(core.logs(100).join()).toContain(code!);
    expect(core.logs(100).join()).not.toContain('PRIVATE-OAUTH-TEXT');
    expect(restarts).toBe(0);
  });
}

stockHermesTest('real stock venv validates before saving, with local HTTP doubles only', async ({ python, upstream }) => {
  let arm: (() => void) | undefined;
  let starts = 0;
  const budgets: number[] = [];
  const ready = Bun.serve({ hostname: '127.0.0.1', port: 0, fetch() {
    if (!arm) throw Error('validation_startup_not_scheduled');
    starts++; arm(); arm = undefined;
    return new Response(null, { status: 204 });
  } });
  // This case proves stock validation/persistence, not cold import throughput.
  // Preload the real stock modules before arming the unchanged command budget.
  // Launcher tests separately prove the product's total command deadline.
  const prefix = `
import httpx, os, urllib.request, contextlib, sys
with contextlib.redirect_stdout(sys.stderr):
    from hermes_cli import auth, auth_commands, web_server
    from hermes_cli.web_routers.config_env import validate_provider_credential
    from hermes_cli.web_models import EnvVarUpdate
    from agent.credential_pool import CredentialPool
urllib.request.urlopen('http://127.0.0.1:${ready.port}/ready').close()
original_client = httpx.AsyncClient
class LocalClient(original_client):
    def __init__(self, *args, **kwargs):
        kwargs['transport'] = httpx.MockTransport(lambda request: httpx.Response(int(os.environ['TEST_STATUS'])))
        super().__init__(*args, **kwargs)
httpx.AsyncClient = LocalClient
`;
  try {
    for (const status of ['401', '503', '429']) {
      const home = join(dir, 'stock-validation-' + status);
      const child = ownHeldCommand(new HermesCredentialsProcess('default', { hermes: stockHermesEntryPoint(home, python), python,
        env: { PATH: Bun.env.PATH, HOME: home, HERMES_HOME: home, PYTHONPATH: upstream, PYTHONDONTWRITEBYTECODE: '1', TEST_STATUS: status },
        helper: prefix + credentialsHelper,
        scheduleTimeout: (expire, ms) => {
          budgets.push(ms);
          let timer: ReturnType<typeof setTimeout> | undefined;
          arm = () => { timer = setTimeout(expire, ms); };
          return () => { arm = undefined; clearTimeout(timer); };
        } }));
      try {
        if (status === '429') {
          await child.setKey(setKey as any);
          const auth = JSON.parse(readFileSync(join(home, 'auth.json'), 'utf8'));
          expect(auth.credential_pool.openrouter).toHaveLength(1);
          expect((await child.status()).providers).toContainEqual({ provider: 'openrouter', auth: 'api_key' });
        } else {
          await expect(child.setKey(setKey as any)).rejects.toThrow(status === '401' ? 'credentials_key_rejected' : 'credentials_validation_failed');
          expect(existsSync(join(home, 'auth.json'))).toBe(false);
        }
      } finally { await child.close(); }
    }
    expect(starts).toBe(4);
    expect(budgets).toEqual([30_000, 30_000, 30_000, 12_000]);
  } finally { ready.stop(true); }
}, 240_000);

stockHermesTest('real stock AuthError wrapped by auth_add_command keeps its typed expiry', async ({ python, upstream }) => {
  const home = join(dir, 'stock-oauth');
  const prefix = `
from hermes_cli import auth_codex
from hermes_cli.auth_constants import AuthError
def fail(*args, **kwargs):
    raise AuthError('PRIVATE-OAUTH-TEXT', code='device_code_timeout')
auth_codex._codex_request_device_code = fail
`;
  const child = new HermesCredentialsProcess('default', { hermes: stockHermesEntryPoint(home, python), python,
    env: { PATH: Bun.env.PATH, HOME: home, HERMES_HOME: home, PYTHONPATH: upstream, PYTHONDONTWRITEBYTECODE: '1' }, helper: prefix + credentialsHelper });
  const proc = child.oauth('openai-codex', () => { throw Error('must not persist'); });
  const results = await Promise.all([proc.challenge, proc.done].map(promise =>
    promise.then(() => 'unexpected_success', error => error instanceof Error ? error.message : 'unexpected_error')));
  expect(results).toEqual(['credentials_oauth_expired', 'credentials_oauth_expired']);
});

for (const code of ['credentials_python_unavailable', 'credentials_runtime_unavailable', 'credentials_runtime_invalid']) {
  test(`encrypted credential failure preserves ${code} and logs the command`, async () => {
    process.status = async () => { throw Error(code); };
    const transport = new E2EAppTransport(store, binding, connector,
      { send: async () => {}, receive: async () => null, close: async () => {} },
      () => {}, { credentials: service });
    const deviceId = crypto.randomUUID(), deviceGeneration = crypto.randomUUID();
    transport.attach({ register: () => ({ deviceId, deviceGeneration }), profile: () => ({ deviceId, deviceGeneration, capabilityRevision: 1, capabilities: [] }), authorize: () => {} } as unknown as SecureAppPort);
    const scope = transport.enrollScope(owner.device.id);
    const payload = { kind: 'app_v3', operation: 'agent_credentials_v1', request_id: id(), scope, body: { command: 'status' }, preview: null };
    const list = store.list(binding);
    await transport.receive(buildEnvelope(newHeader(list, owner.device.id, 1, payload), payload, list, owner.signing));
    const replies = store.outgoing(binding, connector.device.id).map(e => openEnvelope(e, owner.device.id, owner.encryption, list));
    expect(replies.find(p => p.request_id === payload.request_id)?.body).toEqual({ code, retry_after_ms: null });
    expect(core.logs(100).join()).toContain('credentials_operation_failed');
    expect(core.logs(100).join()).toContain('credentials_command_status');
    expect(core.logs(100).join()).toContain(code);
  });
}

for (const acked of [false, true]) {
  test(`mailbox retry after a lost reply (delivery ACK=${acked}) adds one stock key row and restarts once`, async () => {
    const child = runner();
    service = new AgentCredentials(core, store, binding, child, () => now);
    const transport = new E2EAppTransport(store, binding, connector,
      { send: async () => {}, receive: async () => null, close: async () => {} },
      code => core.log(code), { credentials: service });
    const deviceId = crypto.randomUUID(), deviceGeneration = crypto.randomUUID();
    transport.attach({ register: () => ({ deviceId, deviceGeneration }), profile: () => ({ deviceId, deviceGeneration, capabilityRevision: 1, capabilities: [] }), authorize: () => {} } as unknown as SecureAppPort);
    const scope = transport.enrollScope(owner.device.id), request = id();
    const list = store.list(binding);
    const payload = { kind: 'app_v3', operation: 'agent_credentials_v1', request_id: request, scope, body: setKey, preview: null };
    let seq = 0;
    const send = async (body = payload) => {
      const envelope = buildEnvelope(newHeader(list, owner.device.id, ++seq, body), body, list, owner.signing);
      await transport.receive(envelope);
    };
    await send();
    const first = store.outgoing(binding, connector.device.id).at(-1)!;
    // Lose the application result. Its encrypted delivery receipt may already
    // have reached the connector before the app's request times out.
    if (acked) {
      const ack = { kind: 'delivery_ack', epoch: first.header.epoch, sender: connector.device.id, through: first.header.seq, envelope_id: first.header.id, envelope_hash: hex(sha(C(first))) };
      const envelope = buildEnvelope(newHeader(list, owner.device.id, ++seq, ack), ack, list, owner.signing);
      await transport.receive(envelope);
      expect(store.outgoing(binding, connector.device.id).some(e => e.header.id === first.header.id)).toBe(false);
      // Reclamation preserves the exact ACK proof and rejects forged evidence.
      store.applyAck(binding, owner.device.id, { ...ack, kind: 'delivery_ack' });
      expect(() => store.applyAck(binding, owner.device.id, { ...ack, kind: 'delivery_ack', envelope_hash: '00'.repeat(32) })).toThrow('invalid_ack');
      await transport.receive(envelope);
    }
    // A new envelope is needed: replaying the old wire only advances its ACK.
    await send();
    const replies = store.outgoing(binding, connector.device.id).map(e => openEnvelope(e, owner.device.id, owner.encryption, list)).filter(p => p.request_id === request);
    // A delivered result releases its wire, but its application receipt must
    // reproduce the same result without repeating the credential mutation.
    expect(replies).toHaveLength(acked ? 1 : 2);
    const firstPayload = openEnvelope(first, owner.device.id, owner.encryption, list);
    for (const reply of replies) expect(reply).toEqual(firstPayload);
    await send({ ...payload, body: { ...setKey, key: 'CHANGED-PRIVATE-CANARY' } });
    const conflict = openEnvelope(store.outgoing(binding, connector.device.id).at(-1)!, owner.device.id, owner.encryption, list);
    expect(conflict.body.code).toBe('credentials_idempotency_conflict');
    const auth = JSON.parse(readFileSync(join(dir, 'profile/auth.json'), 'utf8'));
    expect(auth.credential_pool.openrouter).toHaveLength(1);
    const cli = JSON.parse(readFileSync(join(dir, 'profile/cli.json'), 'utf8'));
    expect(cli.filter((args: string[]) => args.includes('restart'))).toHaveLength(1);
    expect(core.logs(100).join()).not.toContain(setKey.key);
    await transport.close();
  });
}

test('crash after the real stock save leaves UNKNOWN and never writes or restarts on retry', async () => {
  const child = runner();
  process.setKey = async request => { await child.setKey(request); throw Error('credentials_outcome_unknown'); };
  const request = id();
  await expect(call(setKey, request)).rejects.toThrow('credentials_outcome_unknown');
  await service.close();
  service = new AgentCredentials(core, store, binding, process, () => now);
  await expect(call(setKey, request)).rejects.toThrow('credentials_outcome_unknown');
  expect(JSON.parse(readFileSync(join(dir, 'profile/auth.json'), 'utf8')).credential_pool.openrouter).toHaveLength(1);
  expect(restarts).toBe(0);
  expect(core.logs(100).join()).toContain('credentials_operation_timed_out');
  expect(core.logs(100).join()).not.toContain(setKey.key);
});


test('key then explicit model restarts once; verify receipt replays and status reconciles without inference', async () => {
  const models: (string | undefined)[] = [];
  let inferences = 0;
  process.setDefault = async (_, model) => { models.push(model); };
  process.verify = async () => { inferences++; return { command: 'verify', state: 'verified', provider: 'openrouter', model: 'chosen/model' }; };
  await call({ ...setKey, makeDefault: false });
  expect(writes).toBe(1); expect(restarts).toBe(0);
  await call({ command: 'set_default', provider: 'openrouter', model: 'chosen/model' });
  expect(models).toEqual(['chosen/model']); expect(restarts).toBe(1);
  const verifyId = id();
  const result = await call({ command: 'verify' }, verifyId);
  expect(await call({ command: 'verify' }, verifyId)).toEqual(result);
  const status = await call({ command: 'status', action_id: verifyId });
  expect(status.action).toEqual({ state: 'done', result, code: null });
  expect(inferences).toBe(1); expect(restarts).toBe(1);
  expect(JSON.stringify(store.entries(binding, 'credentials_receipt'))).not.toContain(setKey.key);
  expect(core.logs(100).join()).toContain('credentials_verify_ok');
});

function stockRotationFixture(python: string, upstream: string, commandTimeoutMs?: number, holdCommandClock = true) {
  const home = join(dir, 'stock-rotation');
  const prefix = `
import httpx, os
original_client = httpx.AsyncClient
class LocalClient(original_client):
    def __init__(self, *args, **kwargs):
        kwargs['transport'] = httpx.MockTransport(lambda request: httpx.Response(int(os.environ.get('TEST_STATUS', '200'))))
        super().__init__(*args, **kwargs)
httpx.AsyncClient = LocalClient
`;
  const options = { hermes: stockHermesEntryPoint(home, python), python,
    ...(commandTimeoutMs === undefined ? {} : { commandTimeoutMs }),
    // Outcome-only stock writes/status run with command time held at zero through
    // the existing seam. The product still requests its original deadline; the
    // enclosing case bounds a stalled child. Deadline tests retain real scheduling.
    ...(holdCommandClock ? { scheduleTimeout: (_expire: () => void, _ms: number) => () => {} } : {}),
    env: { PATH: Bun.env.PATH, HOME: home, HERMES_HOME: home, PYTHONPATH: upstream, PYTHONDONTWRITEBYTECODE: '1' },
    helper: prefix + credentialsHelper };
  const child = ownHeldCommand(new HermesCredentialsProcess('default', options));
  return { child, options, file: join(home, 'auth.json') };
}

for (const native of [false, true]) stockHermesTest(`stock ${native ? 'v0.22.5' : 'v0.22.2'} correction replaces only connector-owned pool rows`, async ({ python, upstream }) => {
  const { child, options, file } = stockRotationFixture(python, upstream, undefined, true);
  await child.setKey(setKey as any);
  const first = JSON.parse(readFileSync(file, 'utf8'));
  const oldRow = first.credential_pool.openrouter[0];
  // A same-label credential without connector ownership must survive.
  first.credential_pool.openrouter.push({ ...oldRow, id: 'manual', access_token: 'PRIVATE-USER-KEY', unbound_connector_owned: undefined });
  writeFileSync(file, JSON.stringify(first), { mode: 0o600 });
  const before = await child.status();
  const rejected = ownHeldCommand(new HermesCredentialsProcess('default', { ...options, env: { ...options.env, TEST_STATUS: '401' } }));
  await expect(rejected.setKey({ ...setKey, key: 'PRIVATE-REJECTED' } as any)).rejects.toThrow('credentials_key_rejected');
  expect(JSON.parse(readFileSync(file, 'utf8')).credential_pool.openrouter).toHaveLength(2);
  await child.setKey({ ...setKey, key: 'PRIVATE-CORRECTED' } as any);
  const rows = JSON.parse(readFileSync(file, 'utf8')).credential_pool.openrouter;
  expect(rows).toHaveLength(2);
  expect(rows.some((r: any) => r.id === oldRow.id)).toBe(false);
  expect(rows.find((r: any) => r.id === 'manual').access_token).toBe('PRIVATE-USER-KEY');
  expect(rows.filter((r: any) => r.unbound_connector_owned === true)).toHaveLength(1);
  expect((await child.status()).credential_revision).not.toBe(before.credential_revision);
  // This bound is not the property under test because ownership and replacement rows are asserted with command time controlled, not by elapsed duration.
}, 120_000, native);

for (const native of [false, true]) {
  for (const [field, value] of [['priority', -1], ['agent_key', 'PRIVATE-INFERENCE-KEY'], ['inference_base_url', 'http://127.0.0.1/changed']] as const) {
    stockHermesTest(`stock ${native ? 'v0.22.5' : 'v0.22.2'} credential revision covers ${field}`, async ({ python, upstream }) => {
      const { child, file } = stockRotationFixture(python, upstream);
      await child.setKey(setKey as any);
      const previous = (await child.status()).credential_revision;
      const changed = JSON.parse(readFileSync(file, 'utf8'));
      changed.credential_pool.openrouter[0][field] = value;
      writeFileSync(file, JSON.stringify(changed), { mode: 0o600 });
      expect((await child.status()).credential_revision).not.toBe(previous);
    }, 30000, native);
  }
}

for (const native of [false, true]) {
  for (const boundary of ['before_add', 'write_failure', 'after_add', 'after_cleanup', 'before_priority', 'before_receipt']) {
    stockHermesTest(`stock ${native ? 'v0.22.5' : 'v0.22.2'} replacement crash ${boundary} never loses the working key`, async ({ python, upstream }) => {
      const { child, options, file } = stockRotationFixture(python, upstream, undefined, true);
      await child.setKey(setKey as any);
      const inject = `
from agent.credential_pool import CredentialPool
from hermes_cli import auth
import os
add = CredentialPool.add_entry
move = CredentialPool.move_entry
persist = CredentialPool._persist
save = auth._save_auth_store
def interrupted_persist(self, **kwargs):
    if os.environ['CRASH_BOUNDARY'] == 'write_failure' and any(e.access_token == 'PRIVATE-NEW' for e in self.entries()):
        raise OSError('injected_write_failure')
    return persist(self, **kwargs)
def interrupted_save(store):
    result = save(store)
    rows = store.get('credential_pool', {}).get('openrouter', [])
    if os.environ['CRASH_BOUNDARY'] == 'after_cleanup' and len(rows) == 1 and rows[0].get('access_token') == 'PRIVATE-NEW':
        os._exit(17)
    return result
auth._save_auth_store = interrupted_save
CredentialPool._persist = interrupted_persist
def interrupted_add(self, entry):
    if os.environ['CRASH_BOUNDARY'] == 'before_add': os._exit(17)
    result = add(self, entry)
    if os.environ['CRASH_BOUNDARY'] == 'after_add': os._exit(17)
    return result
def interrupted_move(self, *args):
    if os.environ['CRASH_BOUNDARY'] == 'before_priority': os._exit(17)
    return move(self, *args)
CredentialPool.add_entry = interrupted_add
CredentialPool.move_entry = interrupted_move
`;
      const helper = options.helper.replace(credentialsHelper, inject + credentialsHelper);
      const broken = ownHeldCommand(new HermesCredentialsProcess('default', { ...options, helper,
        env: { ...options.env, CRASH_BOUNDARY: boundary } }));
      if (boundary === 'before_receipt') await broken.setKey({ ...setKey, key: 'PRIVATE-NEW' } as any);
      else await expect(broken.setKey({ ...setKey, key: 'PRIVATE-NEW' } as any)).rejects.toThrow();
      const rows = JSON.parse(readFileSync(file, 'utf8')).credential_pool.openrouter;
      expect(rows.length).toBeGreaterThan(0);
      expect(rows.some((row: any) => ['PRIVATE-NEW', setKey.key].includes(row.access_token))).toBe(true);
      if (!['before_add', 'write_failure'].includes(boundary)) expect(rows.sort((a: any, b: any) => a.priority - b.priority)[0].access_token).toBe('PRIVATE-NEW');
      const beforeStatus = readFileSync(file, 'utf8');
      await child.status();
      expect(readFileSync(file, 'utf8')).toBe(beforeStatus);
      await child.recover();
      expect(JSON.parse(readFileSync(file, 'utf8')).credential_pool.openrouter.filter((r: any) => r.unbound_connector_owned)).toHaveLength(1);
      // This bound is not the property under test because crash-boundary key preservation is checked after recovery, with command time controlled.
    }, 120_000, native);
  }
  stockHermesTest(`stock ${native ? 'v0.22.5' : 'v0.22.2'} routing changes invalidate verification revision`, async ({ python, upstream }) => {
    const { child, file } = stockRotationFixture(python, upstream);
    await child.setKey(setKey as any);
    const config = join(file, '..', 'config.yaml');
    writeFileSync(config, 'model:\n  provider: anthropic\n  default: claude-test\n  base_url: https://a.invalid/anthropic\n');
    let previous = (await child.status()).credential_revision;
    for (const extra of ['base_url: https://b.invalid/anthropic', 'api_mode: anthropic_messages', 'openai_runtime: codex_app_server', 'key_env: CUSTOM_KEY']) {
      writeFileSync(config, 'model:\n  provider: anthropic\n  default: claude-test\n  ' + extra + '\n');
      const next = (await child.status()).credential_revision;
      expect(next).not.toBe(previous); previous = next;
    }
    for (const value of ['http://127.0.0.1:1', 'http://127.0.0.1:2']) {
      writeFileSync(join(file, '..', '.env'), 'ANTHROPIC_BASE_URL=' + value + '\nCUSTOM_KEY=PRIVATE-ROUTING-KEY\n', { mode: 0o600 });
      const next = (await child.status()).credential_revision;
      expect(next).not.toBe(previous); previous = next;
    }
  }, 60000, native);
}

for (const native of [false, true]) stockHermesTest(`stock ${native ? 'v0.22.5' : 'v0.22.2'} completed replacement receipt replays without another save`, async ({ python, upstream }) => {
  const { child, options, file } = stockRotationFixture(python, upstream);
  await child.setKey(setKey as any);
  service = new AgentCredentials(core, store, binding, child, () => now);
  const request = id();
  const input = { ...setKey, key: 'PRIVATE-REPLACEMENT', makeDefault: false };
  const result = await call(input, request);
  const durable = readFileSync(file, 'utf8');
  await service.close();
  const forbid = `
from agent.credential_pool import CredentialPool
def refused_add(self, entry): raise RuntimeError('unexpected_second_save')
CredentialPool.add_entry = refused_add
`;
  const replay = ownHeldCommand(new HermesCredentialsProcess('default', { ...options, helper: options.helper.replace(credentialsHelper, forbid + credentialsHelper) }));
  service = new AgentCredentials(core, store, binding, replay, () => now);
  expect(await call(input, request)).toEqual(result);
  expect(readFileSync(file, 'utf8')).toBe(durable);
  expect(JSON.parse(durable).credential_pool.openrouter.filter((r: any) => r.unbound_connector_owned)).toHaveLength(1);
  expect(core.logs(100).join()).not.toContain(input.key);
}, 60000, native);

test('pending cleanup joins the explicit model restart instead of restarting twice', async () => {
  let pending = false;
  process.recover = async () => { if (pending) { restarts++; pending = false; } };
  process.setKey = async () => { writes++; pending = true; };
  process.restart = async () => { restarts++; pending = false; };
  await call({ ...setKey, makeDefault: false });
  await call({ command: 'status' }); // App mutation callback refreshes status.
  await call({ command: 'set_default', provider: 'openrouter', model: 'chosen/model' });
  expect(writes).toBe(1);
  expect(restarts).toBe(1);
});

test('connector startup never recovers a Hermes pool for an OpenClaw binding', async () => {
  const other = core.createOpenClawBinding('other-agent', 'ws://127.0.0.1:1').id;
  let recoveries = 0;
  process.recover = async () => { recoveries++; };
  const unrelated = new AgentCredentials(core, store, other, process, () => now);
  await unrelated.close();
  expect(recoveries).toBe(0);
});

test('startup recovery failure is diagnosed without retaining private errors', async () => {
  process.recover = async () => { throw Error('PRIVATE-RECOVERY-ERROR'); };
  const recovering = new AgentCredentials(core, store, binding, process, () => now);
  await Promise.resolve();
  await recovering.close();
  const codes = core.logs(100).join();
  expect(codes).toContain('credentials_pool_startup_recovery_failed');
  expect(codes).toContain('credentials_error_type_exception');
  expect(codes).toContain('credentials_hermes_failed');
  expect(codes).not.toContain('PRIVATE-RECOVERY-ERROR');
});

test('shutdown cancels startup recovery before joining its serial chain and diagnoses cancellation', async () => {
  await service.close();
  let entered!: () => void, cancelRecovery!: (error: Error) => void;
  const started = new Promise<void>(resolve => entered = resolve);
  process.recover = () => new Promise<void>((_, reject) => { cancelRecovery = reject; entered(); });
  process.close = async () => { cancelRecovery(Error('credentials_cancelled')); };
  service = new AgentCredentials(core, store, binding, process, () => now);
  await started;
  await service.close();
  const codes = core.logs(100).join();
  expect(codes).toContain('credentials_pool_startup_recovery_cancelled');
  expect(codes).toContain('credentials_error_type_exception');
  expect(codes).toContain('credentials_cancelled');
  expect(codes).not.toContain('credentials_pool_startup_recovery_failed');
}, 2000);

for (const phase of ['key', 'verify', 'restart'] as const) {
  test(`shutdown during ${phase} joins cancellation, retains UNKNOWN and never replays a mutation`, async () => {
    await service.close();
    let entered!: () => void, cancelWork!: (error: Error) => void;
    const started = new Promise<void>(resolve => entered = resolve);
    const held = () => new Promise<never>((_, reject) => { cancelWork = reject; entered(); });
    if (phase === 'key') process.setKey = async () => { writes++; await held(); };
    if (phase === 'verify') process.verify = () => held();
    if (phase === 'restart') process.restart = async () => { restarts++; await held(); };
    process.close = async () => { cancelWork(Error('credentials_cancelled')); };
    service = new AgentCredentials(core, store, binding, process, () => now);
    const request = id(), input = phase === 'key' ? { ...setKey, makeDefault: false }
      : phase === 'verify' ? { command: 'verify' } : { command: 'set_default', provider: 'openrouter', model: 'chosen/model' };
    const outcome = call(input, request).then(() => null, error => error);
    await started;
    await service.close();
    expect((await outcome)?.message).toBe('credentials_cancelled');
    const codes = core.logs(100).join();
    expect(codes).toContain('credentials_operation_cancelled');
    expect(codes).toContain('credentials_error_type_exception');
    expect(codes).toContain('credentials_cancelled');
    if (phase !== 'key') expect(codes).toContain(`credentials_${phase}_cancelled`);
    const effects = { writes, restarts };
    service = new AgentCredentials(core, store, binding, process, () => now);
    expect((await call({ command: 'status', action_id: request })).action).toEqual({ state: 'unknown', result: null, code: null });
    await expect(call(input, request)).rejects.toThrow('credentials_outcome_unknown');
    expect({ writes, restarts }).toEqual(effects);
    expect(core.logs(100).join()).not.toContain(setKey.key);
  }, 2000);
}


// Exercise the actual detached source, keeping stock persistence on both releases.
function detachedCredentialsWorker(): string {
  const match = /worker = ("[^\n]*") \+ r"""\n([\s\S]*?)\n"""/.exec(credentialsHelper)!;
  return JSON.parse(match[1]!) + '\n' + match[2]!;
}
const lifecycleFixture = new URL('../fixtures/credentials-lifecycle.py', import.meta.url).pathname;
for (const native of [false, true]) {
  const version = native ? 'v0.22.5' : 'v0.22.2';
  for (const kind of ['systemd', 'launchd', 'windows', 'manual']) {
    for (const boundary of ['cleanup_failure', 'before_stop', 'after_stop', 'after_cleanup', 'after_start', 'before_clear', 'restart_failure']) {
      stockHermesTest(`round6 stock ${version} restart obligation ${kind} survives ${boundary}`, async ({ python, upstream }) => {
        // Recovery includes stock imports and the detached supervisor worker.
        // Keep its command override inside the existing 60 s case deadline;
        // key writes also exercise the product default in the cold-start cell.
        const { child, options, file } = stockRotationFixture(python, upstream, 30_000);
        const helper = options.helper;
        // One cell deterministically models finite startup beyond the old
        // 12 s deadline, then restores normal helpers for crash recovery.
        if (!native && kind === 'launchd' && boundary === 'restart_failure') {
          options.helper = 'import time; time.sleep(12.1)\n' + helper;
          // A real cold-start delay must fit the PRODUCT key-write deadline,
          // independently of this crash-recovery fixture's command override.
          const coldOptions = { ...options }; delete coldOptions.commandTimeoutMs; delete coldOptions.scheduleTimeout;
          await new HermesCredentialsProcess('default', coldOptions).setKey(setKey as any);
        } else {
          await child.setKey(setKey as any);
        }
        options.helper = helper;
        const home = join(file, '..');
        const store = JSON.parse(readFileSync(file, 'utf8'));
        const old = store.credential_pool.openrouter[0];
        store.credential_pool.openrouter = [{ ...old, id: 'replacement', priority: 0, unbound_connector_generation: old.unbound_connector_generation + 1024 }, { ...old, priority: 1 }];
        writeFileSync(file, JSON.stringify(store));
        const log = join(home, 'logs/unbound-credentials-restart.log');
        mkdirSync(join(home, 'logs'), { recursive: true });
        const env = { ...options.env, ROUND6_KIND: kind, ROUND6_BOUNDARY: boundary, ROUND6_FIXTURE: lifecycleFixture };
        const worker = Bun.spawn([python, '-c', readFileSync(lifecycleFixture, 'utf8') + '\n' + detachedCredentialsWorker(), log, kind, options.hermes, 'default', '101', '1'], { env, stdout: 'ignore', stderr: 'ignore' });
        await worker.exited;
        const events = readFileSync(join(home, 'round6-events.jsonl'), 'utf8').trim().split('\n').map(line => JSON.parse(line));
        expect(events[0].verb).toBe('stop');
        if (boundary === 'cleanup_failure') {
          expect(JSON.parse(readFileSync(join(home, 'round6-runtime.json'), 'utf8')).pid).toBe(202);
          expect(readFileSync(log, 'utf8')).toContain('credentials_pool_cleanup_failed');
        }
        if (boundary === 'restart_failure') expect(readFileSync(log, 'utf8')).toContain('credentials_restart_failed');
        const recovering = ownHeldCommand(new HermesCredentialsProcess('default', { ...options, env,
          helper: readFileSync(lifecycleFixture, 'utf8') + '\n' + options.helper,
          readinessTimeoutMs: 10000, log: (code, count) => core.log(code, count) }));
        await recovering.recover();
        expect(JSON.parse(readFileSync(join(home, 'round6-runtime.json'), 'utf8')).pid).toBeGreaterThan(0);
        expect(existsSync(join(home, '.unbound-credentials-restart.json'))).toBe(false);
        expect(events[0].marker?.operation_id).toMatch(/^[a-f0-9]{32}$/);
        expect(events[0].marker.kind).toBe(kind);
        const recoveredEvents = readFileSync(join(home, 'round6-events.jsonl'), 'utf8').trim().split('\n').map(line => JSON.parse(line));
        expect(recoveredEvents.every(event => event.marker?.operation_id === events[0].marker.operation_id)).toBe(true);
        expect(JSON.parse(readFileSync(file, 'utf8')).credential_pool.openrouter.map((row: any) => row.id)).toEqual(['replacement']);
        expect(core.logs(100).join()).toContain('credentials_pool_recovery_ok');
        expect(core.logs(100).map(line => JSON.parse(line))).toContainEqual(expect.objectContaining({ code: 'credentials_restart_operation', count: parseInt(events[0].marker.operation_id.slice(0, 7), 16) + 1 }));
        expect(readFileSync(log, 'utf8')).not.toContain('PRIVATE-INJECTED-ERROR');
      }, 60000, native);
    }
  }
  stockHermesTest(`round6 stock ${version} external supervisor never cleans behind replacement writer`, async ({ python, upstream }) => {
    const { child, options, file } = stockRotationFixture(python, upstream);
    await child.setKey(setKey as any);
    const store = JSON.parse(readFileSync(file, 'utf8'));
    const old = store.credential_pool.openrouter[0];
    store.credential_pool.openrouter.push({ ...old, id: 'replacement', unbound_connector_generation: old.unbound_connector_generation + 1024 });
    writeFileSync(file, JSON.stringify(store));
    const log = join(file, '..', 'logs/unbound-credentials-restart.log'); mkdirSync(join(log, '..'), { recursive: true });
    const worker = Bun.spawn([python, '-c', readFileSync(lifecycleFixture, 'utf8') + '\n' + detachedCredentialsWorker(), log, 'external', options.hermes, 'default', '101', '1'], { env: options.env, stdout: 'ignore', stderr: 'ignore' });
    await worker.exited;
    expect(JSON.parse(readFileSync(file, 'utf8')).credential_pool.openrouter).toHaveLength(2);
    expect(readFileSync(log, 'utf8')).toContain('credentials_cleanup_external_supervisor_blocked');
    const live = ownHeldCommand(new HermesCredentialsProcess('default', { ...options,
      env: { ...options.env, ROUND6_KIND: 'manual', ROUND6_FIXTURE: lifecycleFixture },
      helper: readFileSync(lifecycleFixture, 'utf8') + '\n' + options.helper,
      readinessTimeoutMs: 10000, log: (code, count) => core.log(code, count) }));
    await live.prepareRestart();
    await expect(live.restart()).rejects.toThrow('credentials_restart_failed');
    expect(core.logs(100).join()).toContain('credentials_cleanup_external_supervisor_blocked');
    expect(JSON.parse(readFileSync(file, 'utf8')).credential_pool.openrouter).toHaveLength(2);
  }, 60000, native);
  stockHermesTest(`round6 stock ${version} status is read only with pending rows and stopped gateway`, async ({ python, upstream }) => {
    const { child, file } = stockRotationFixture(python, upstream);
    await child.setKey(setKey as any);
    const store = JSON.parse(readFileSync(file, 'utf8'));
    const row = store.credential_pool.openrouter[0];
    store.credential_pool.openrouter.push({ ...row, id: 'replacement', unbound_connector_generation: row.unbound_connector_generation + 1024 });
    writeFileSync(file, JSON.stringify(store));
    const before = readFileSync(file, 'utf8');
    await child.status(); await child.providers();
    expect(readFileSync(file, 'utf8')).toBe(before);
  }, 60000, native);
  stockHermesTest(`round6 stock ${version} revision excludes unrelated secrets and uses a persistent private key`, async ({ python, upstream }) => {
    const { child, options, file } = stockRotationFixture(python, upstream);
    await child.setKey(setKey as any);
    const before = (await child.status()).credential_revision;
    const config = join(file, '..', 'config.yaml');
    writeFileSync(config, 'platforms:\n  bluebubbles:\n    password: PRIVATE-428\n');
    writeFileSync(join(file, '..', '.env'), 'BLUEBUBBLES_PASSWORD=PRIVATE-428\n');
    const other = ownHeldCommand(new HermesCredentialsProcess('default', { ...options, env: { ...options.env, BLUEBUBBLES_PASSWORD: 'PRIVATE-429' } }));
    expect((await other.status()).credential_revision).toBe(before);
    const key = join(file, '..', '.unbound-credentials-revision-key');
    expect(statSync(key).mode & 0o777).toBe(0o600);
    expect(JSON.stringify(await other.status())).not.toContain(readFileSync(key).toString('hex'));
    writeFileSync(key, new Uint8Array(32).fill(42));
    const rekeyed = ownHeldCommand(new HermesCredentialsProcess('default', options));
    expect((await rekeyed.status()).credential_revision).not.toBe(before);
    writeFileSync(key, new Uint8Array(1));
    const codes: string[] = [];
    expect(() => new HermesCredentialsProcess('default', { ...options, log: code => codes.push(code) })).toThrow('credentials_revision_key_unavailable');
    expect(codes).toContain('credentials_revision_key_failed');
    expect(codes).toContain('credentials_error_type_exception');
    expect(codes).toContain('credentials_revision_key_unavailable');
  }, 60000, native);
}

for (const native of [false, true]) stockHermesTest(`round6 stock ${native ? 'v0.22.5' : 'v0.22.2'} app status between key correction and model selection restarts once`, async ({ python, upstream }) => {
  const { child, options, file } = stockRotationFixture(python, upstream);
  await child.setKey(setKey as any);
  const live = ownHeldCommand(new HermesCredentialsProcess('default', { ...options,
    env: { ...options.env, ROUND6_FIXTURE: lifecycleFixture },
    helper: readFileSync(lifecycleFixture, 'utf8') + '\n' + options.helper,
    readinessTimeoutMs: 10000 }));
  live.setDefault = async (_provider, model) => {
    writeFileSync(join(file, '..', 'config.yaml'), 'model:\n  provider: openrouter\n  default: ' + model + '\n');
  };
  service = new AgentCredentials(core, store, binding, live, () => now);
  await call({ ...setKey, key: 'PRIVATE-CORRECTION', makeDefault: false });
  await call({ command: 'status' });
  await call({ command: 'set_default', provider: 'openrouter', model: 'chosen/model' });
  const events = readFileSync(join(file, '..', 'round6-events.jsonl'), 'utf8').trim().split('\n').map(line => JSON.parse(line));
  expect(events.filter(event => ['start', 'restart'].includes(event.verb))).toHaveLength(1);
  expect(JSON.parse(readFileSync(file, 'utf8')).credential_pool.openrouter).toHaveLength(1);
}, 60000, native);

for (const native of [false, true]) stockHermesTest(`round6 stock ${native ? 'v0.22.5' : 'v0.22.2'} failed recovery is visible to status without restarting it`, async ({ python, upstream }) => {
  const { child, options, file } = stockRotationFixture(python, upstream);
  await child.setKey(setKey as any);
  const home = join(file, '..');
  writeFileSync(join(home, '.unbound-credentials-restart.json'), JSON.stringify({ operation_id: 'a'.repeat(32), kind: 'systemd' }));
  writeFileSync(join(home, 'round6-runtime.json'), '{}');
  const live = ownHeldCommand(new HermesCredentialsProcess('default', { ...options,
    env: { ...options.env, ROUND6_BOUNDARY: 'restart_failure', ROUND6_FIXTURE: lifecycleFixture },
    helper: readFileSync(lifecycleFixture, 'utf8') + '\n' + options.helper,
    readinessTimeoutMs: 10000, log: (code, count) => core.log(code, count) }));
  await expect(live.recover()).rejects.toThrow('credentials_restart_failed');
  const before = readFileSync(join(home, 'round6-events.jsonl'), 'utf8');
  await expect(live.status()).rejects.toThrow('credentials_restart_failed');
  process.status = () => live.status();
  await expect(call({ command: 'status' })).rejects.toThrow('credentials_applied_restart_failed');
  expect(core.logs(100).join()).toContain('credentials_applied_restart_failed');
  expect(readFileSync(join(home, 'round6-events.jsonl'), 'utf8')).toBe(before);
  expect(core.logs(100).join()).toContain('credentials_pool_recovery_failed');
  expect(core.logs(100).join()).toContain('credentials_restart_failed');
  await live.recover();
  expect((await live.status()).command).toBe('status');
  expect(existsSync(join(home, '.unbound-credentials-restart.json'))).toBe(false);
}, 60000, native);

for (const native of [false, true]) stockHermesTest(`stock ${native ? 'v0.22.5' : 'v0.22.2'} private revision retains custom aliases and inherited routing inputs`, async ({ python, upstream }) => {
  const { child, options, file } = stockRotationFixture(python, upstream);
  await child.setKey(setKey as any);
  let previous = (await child.status()).credential_revision;
  for (const config of [
    'providers:\n  alpha:\n    base_url: https://a.invalid/v1\n    api_mode: chat_completions\n',
    'providers:\n  beta:\n    base_url: https://a.invalid/v1\n    api_mode: chat_completions\n',
    'providers:\n  beta:\n    base_url: https://a.invalid/v1\n    api_mode: anthropic_messages\n',
    'custom_providers:\n  - name: First\n    provider_key: primary\n    base_url: https://a.invalid/v1\n',
    'custom_providers:\n  - name: Second\n    provider_key: primary\n    base_url: https://a.invalid/v1\n',
    'custom_providers:\n  - name: Second\n    provider_key: secondary\n    base_url: https://a.invalid/v1\n',
  ]) {
    writeFileSync(join(file, '..', 'config.yaml'), config);
    const next = (await child.status()).credential_revision;
    expect(next).not.toBe(previous); previous = next;
  }
  for (const endpoint of ['https://a.invalid/v1', 'https://b.invalid/v1']) {
    const inherited = ownHeldCommand(new HermesCredentialsProcess('default', { ...options, env: { ...options.env, OPENROUTER_BASE_URL: endpoint } }));
    const next = (await inherited.status()).credential_revision;
    expect(next).not.toBe(previous); previous = next;
  }
}, 60000, native);


test('private revision key belongs to connector storage before any status command', async () => {
  const recover = spyOn(HermesCredentialsProcess.prototype, 'recover').mockResolvedValue(undefined);
  const status = spyOn(HermesCredentialsProcess.prototype, 'status').mockResolvedValue({ command: 'status', providers: [], default_provider: null, default_model: null });
  const isolated = new AgentCredentials(core, store, binding);
  try {
    await Promise.resolve(); await Promise.resolve();
    const key = join(core.dataDir, 'credentials-revision.key');
    expect(existsSync(key)).toBe(true);
    expect(statSync(key).mode & 0o777).toBe(0o600);
    const before = readFileSync(key);
    await isolated.handle(owner.device.id, id(), { command: 'status' });
    expect(readFileSync(key)).toEqual(before);
    expect(recover).toHaveBeenCalledTimes(1);
  } finally { await isolated.close(); recover.mockRestore(); status.mockRestore(); }
});

for (const native of [false, true]) for (const trigger of ['save', 'recovery']) {
  stockHermesTest(`round6 stock ${native ? 'v0.22.5' : 'v0.22.2'} ${trigger} waits for supervisor stop between respawns`, async ({ python, upstream }) => {
    const { child, options, file } = stockRotationFixture(python, upstream);
    await child.setKey(setKey as any);
    const home = join(file, '..');
    writeFileSync(join(home, 'round6-runtime.json'), '{}');
    const live = ownHeldCommand(new HermesCredentialsProcess('default', { ...options,
      env: { ...options.env, ROUND6_KIND: 'systemd', ROUND6_FIXTURE: lifecycleFixture },
      helper: readFileSync(lifecycleFixture, 'utf8') + '\n' + options.helper,
      readinessTimeoutMs: 10000 }));
    if (trigger === 'save') {
      await live.setKey({ ...setKey, key: 'PRIVATE-REPLACEMENT', makeDefault: false } as any);
      expect(JSON.parse(readFileSync(file, 'utf8')).credential_pool.openrouter).toHaveLength(2);
    } else {
      const saved = JSON.parse(readFileSync(file, 'utf8'));
      const old = saved.credential_pool.openrouter[0];
      saved.credential_pool.openrouter.push({ ...old, id: 'replacement', unbound_connector_generation: old.unbound_connector_generation + 1024 });
      writeFileSync(file, JSON.stringify(saved));
    }
    await live.recover();
    const events = readFileSync(join(home, 'round6-events.jsonl'), 'utf8').trim().split('\n').map(line => JSON.parse(line));
    expect(events.map(event => event.verb)).toEqual(['stop', 'cleanup', 'start']);
    expect(events.every(event => event.marker?.operation_id === events[0].marker.operation_id)).toBe(true);
    expect(JSON.parse(readFileSync(file, 'utf8')).credential_pool.openrouter).toHaveLength(1);
  }, 60000, native);
}

test('shutdown commits runner lifecycle and startup cancellation as one outcome', async () => {
  await service.close();
  let release!: () => void, entered!: () => void;
  const waiting = new Promise<void>(resolve => release = resolve);
  const ready = new Promise<void>(resolve => entered = resolve);
  const recover = spyOn(HermesCredentialsProcess.prototype, 'recover').mockImplementation(async () => {
    entered(); await waiting; throw Error('credentials_cancelled');
  });
  const closeRunner = HermesCredentialsProcess.prototype.close;
  const close = spyOn(HermesCredentialsProcess.prototype, 'close').mockImplementation(async function (this: HermesCredentialsProcess) {
    await closeRunner.call(this); release();
  });
  const groups: string[][] = [];
  let depth = 0;
  const transaction = core.transaction.bind(core);
  const record: string[] = [];
  const log = core.log.bind(core);
  const logSpy = spyOn(core, 'log').mockImplementation((code, count) => { record.push(code); log(code, count); });
  const transactionSpy = spyOn(core, 'transaction').mockImplementation(work => {
    const start = record.length, outermost = depth++ === 0;
    try { return transaction(work); }
    finally { depth--; if (outermost) groups.push(record.slice(start)); }
  });
  service = new AgentCredentials(core, store, binding);
  try {
    await ready;
    await service.close();
    expect(groups.filter(group => group.includes('credentials_process_shutdown_started'))).toEqual([[
      'credentials_process_shutdown_started', 'credentials_process_shutdown_ok',
      'credentials_pool_startup_recovery_cancelled', 'credentials_error_type_exception', 'credentials_cancelled',
    ]]);
  } finally { release(); await service.close(); transactionSpy.mockRestore(); logSpy.mockRestore(); close.mockRestore(); recover.mockRestore(); }
});

  };
  register();
  if (inventoryOnly && (!names.length || new Set(names).size !== names.length)) throw Error('credential_group_empty_or_duplicate');
  return names;
}
