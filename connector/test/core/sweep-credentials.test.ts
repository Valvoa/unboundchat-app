// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { HermesCredentialsProcess } from '../../src/core/hermes-credentials-process';
import { credentialsHelper } from '../../src/core/hermes-credentials-helper';
import { DeliveryStore } from '../../src/core/store';
import { AgentCredentials } from '../../src/e2e/agent-credentials';
import { hex, random } from '../../src/e2e/crypto';
import { createIdentity } from '../../src/e2e/pairing';
import { E2EStore } from '../../src/e2e/store';
import { signList } from '../../src/e2e/wire';
import { stockHermesEntryPoint, stockHermesTest } from '../helpers/stock-hermes';

for (const failure of [true, false]) test(`provider and exact model commit as a single configuration replacement failure=${failure}`, async () => {
  const dir = mkdtempSync(join(import.meta.dir, '.sweep-config-'));
  const before = { model: { provider: 'gemini', default: 'old/model', context_length: 1234 }, extra: { preserved: true } };
  writeFileSync(join(dir, 'config.json'), JSON.stringify(before));
  const binary = join(dir, 'hermes');
  // Reproduce the old two-process write: a failed second command leaves the
  // provider durable. The helper double instead replaces the entire document.
  writeFileSync(binary, `#!/usr/bin/python3
import json,sys,os
from pathlib import Path
p=Path(os.environ['HERMES_HOME'])/'config.json'
c=json.loads(p.read_text())
key=sys.argv[5].split('.')[-1]
if key=='default' and os.environ.get('CREDENTIALS_TEST_CONFIG_FAILURE'): sys.exit(1)
c['model'][key]=sys.argv[-1]
p.write_text(json.dumps(c))
`, { mode: 0o700 });
  const codes: string[] = [];
  const runner = new HermesCredentialsProcess('default', { hermes: binary, python: '/usr/bin/python3', env: { PATH: '/usr/bin:/bin', HERMES_HOME: dir, ...(failure ? { CREDENTIALS_TEST_CONFIG_FAILURE: '1' } : {}) },
    helper: readFileSync(new URL('../fixtures/fake-hermes-api.py', import.meta.url), 'utf8') + '\n' + credentialsHelper, log: code => codes.push(code) });
  try {
    if (failure) await expect(runner.setDefault('openrouter', '--exact/model')).rejects.toThrow('credentials_hermes_failed');
    else await runner.setDefault('openrouter', '--exact/model');
    expect(JSON.parse(readFileSync(join(dir, 'config.json'), 'utf8'))).toEqual(failure ? before : { ...before, model: { ...before.model, provider: 'openrouter', default: '--exact/model' } });
    expect(codes).toContain(failure ? 'credentials_default_failed' : 'credentials_default_ok');
    expect(codes.join()).not.toContain('PRIVATE');
  } finally { await runner.close(); rmSync(dir, { recursive: true, force: true }); }
});

stockHermesTest('stock configuration transaction saves the exact pair and preserves unrelated config', async ({ python, upstream }) => {
  const dir = mkdtempSync(join(import.meta.dir, '.sweep-stock-config-'));
  writeFileSync(join(dir, 'config.yaml'), 'model:\n  provider: gemini\n  default: old/model\nagent:\n  max_turns: 23\n');
  const runner = new HermesCredentialsProcess('default', { hermes: stockHermesEntryPoint(dir, python), python,
    env: { PATH: Bun.env.PATH, HOME: dir, HERMES_HOME: dir, PYTHONPATH: upstream, PYTHONDONTWRITEBYTECODE: '1' } });
  try {
    await runner.setDefault('openrouter', 'exact/model');
    const status = await runner.status();
    expect(status.default_provider).toBe('openrouter'); expect(status.default_model).toBe('exact/model');
    expect(readFileSync(join(dir, 'config.yaml'), 'utf8')).toContain('max_turns: 23');
  } finally { await runner.close(); rmSync(dir, { recursive: true, force: true }); }
}, 30000);

for (const timeout of [false, true]) test(`interrupted configuration save never exposes half a provider/model pair timeout=${timeout}`, async () => {
  const dir = mkdtempSync(join(import.meta.dir, '.sweep-held-config-'));
  const before = { model: { provider: 'gemini', default: 'old/model' } };
  writeFileSync(join(dir, 'config.json'), JSON.stringify(before));
  let started!: () => void, expire!: () => void;
  const waiting = new Promise<void>(r => { started = r; });
  const barrier = Bun.serve({ hostname: '127.0.0.1', port: 0, fetch() { started(); return new Response(null, { status: 204 }); } });
  const hold = `Path(os.environ['HERMES_HOME']+'/helper.pid').write_text(str(os.getpid()))\nimport http.client\nc=http.client.HTTPConnection('127.0.0.1', ${barrier.port})\nc.request('POST', '/')\nc.getresponse().read()\nc.close()\ntime.sleep(60)\n`;
  const binary = join(dir, 'hermes');
  writeFileSync(binary, `#!/usr/bin/python3
import json,sys,os,time
from pathlib import Path
p=Path(os.environ['HERMES_HOME'])/'config.json'
c=json.loads(p.read_text()); c['model']['provider']=sys.argv[-1]; p.write_text(json.dumps(c))
${hold}`, { mode: 0o700 });
  const prefix = readFileSync(new URL('../fixtures/fake-hermes-api.py', import.meta.url), 'utf8');
  const codes: string[] = [];
  const runner = new HermesCredentialsProcess('default', { hermes: binary, python: '/usr/bin/python3', env: { PATH: '/usr/bin:/bin', HERMES_HOME: dir },
    helper: prefix + '\n' + `def held_save(value):\n` + hold.split('\n').filter(Boolean).map(line => '    ' + line).join('\n') + '\nconfig.save_config = held_save\n' + credentialsHelper,
    scheduleTimeout(callback) { expire = callback; return () => {}; }, log: code => codes.push(code) });
  const outcome = runner.setDefault('openrouter', 'exact/model').then(() => null, error => error);
  try {
    await waiting;
    if (timeout) expire(); else await runner.close();
    expect((await outcome)?.message).toBe(timeout ? 'credentials_timed_out' : 'credentials_cancelled');
    expect(JSON.parse(readFileSync(join(dir, 'config.json'), 'utf8'))).toEqual(before);
    expect(codes).toContain(timeout ? 'credentials_default_timed_out' : 'credentials_default_cancelled');
    expect(codes).toContain('credentials_error_type_exception');
    expect(() => process.kill(Number(readFileSync(join(dir, 'helper.pid'), 'utf8')), 0)).toThrow();
    await runner.close();
    await expect(runner.setDefault('openrouter', 'another/model')).rejects.toThrow('credentials_cancelled');
  } finally { await runner.close(); await outcome; await barrier.stop(true); rmSync(dir, { recursive: true, force: true }); }
});

// A hand-started gateway: running PID, no installed service, no external
// supervisor. The guard double exists under exactly one name, or neither.
async function withManualGateway(guard: string, owned: boolean, body: (f: { act: (request: unknown) => Promise<any>; runner: HermesCredentialsProcess; stored: () => string[]; before: string[]; logs: () => string }) => Promise<void>, env: Record<string, string> = {}) {
  const dir = mkdtempSync(join(import.meta.dir, '.sweep-manual-restart-'));
  const core = new DeliveryStore(join(dir, 'connector')), binding = core.createBinding('default').binding.id;
  const store = new E2EStore(core.db, new Uint8Array(32).fill(17)), owner = createIdentity(true);
  store.install(signList({ v: 1, binding, epoch: 1, owner_key: owner.device.sign_key, previous: '00'.repeat(32), connector: createIdentity().device, devices: [owner.device] }, 'owner', owner.signing), owner.device.sign_key);
  const files = ['config.json', 'auth.json'].map(name => join(dir, name));
  writeFileSync(files[0]!, JSON.stringify({ model: { provider: 'gemini', default: 'old/model' } }));
  writeFileSync(files[1]!, JSON.stringify({ credential_pool: { openrouter: [{ access_token: 'OLD-CANARY', auth_type: 'api_key' }] } }));
  writeFileSync(join(dir, 'restart.json'), JSON.stringify({ pid: 4242, gateway_state: 'running' }));
  const binary = join(dir, 'hermes');
  writeFileSync(binary, '#!/bin/sh\n[ -z "$CREDENTIALS_TEST_LOGOUT_REFUSED" ] || exit 1\nrm "$HERMES_HOME/auth.json"\n', { mode: 0o700 });
  const runner = new HermesCredentialsProcess('default', { hermes: binary, python: '/usr/bin/python3', log: code => core.log(code),
    env: { PATH: '/usr/bin:/bin', HERMES_HOME: dir, CREDENTIALS_TEST_RESTART_GUARD: guard, ...(owned ? { CREDENTIALS_TEST_SERVICE_PID: '4242' } : {}), ...env },
    helper: readFileSync(new URL('../fixtures/fake-hermes-api.py', import.meta.url), 'utf8') + '\n' + credentialsHelper });
  // Only the plan is under test; the detached restart worker has its own suite.
  runner.restart = async () => {};
  const service = new AgentCredentials(core, store, binding, runner);
  const stored = () => files.map(path => readFileSync(path, 'utf8'));
  try {
    await body({ act: request => service.handle(owner.device.id, hex(random(16)), request), runner, stored, before: stored(), logs: () => core.logs(200).join() });
  } finally { await service.close(); await runner.close(); store.destroy(); core.close(); rmSync(dir, { recursive: true, force: true }); }
}

for (const guard of ['new', 'old']) test(`a hand-started gateway changes its default model with the ${guard} restart guard name`, async () => {
  await withManualGateway(guard, false, async ({ act, runner, stored, logs }) => {
    expect(await act({ command: 'set_default', provider: 'openrouter', model: 'chosen/model' })).toEqual({ command: 'set_default', state: 'ok' });
    expect(runner['restartPlan']).toMatchObject({ kind: null, scoped: false });
    expect(JSON.parse(stored()[0]!).model).toEqual({ provider: 'openrouter', default: 'chosen/model' });
    expect(logs()).toContain('credentials_restart_path_manual');
  });
}, 30000);

for (const [guard, owned] of [['new', true], ['old', true], ['none', false]] as const) test(`a restart guard that refuses or is missing changes nothing guard=${guard}`, async () => {
  await withManualGateway(guard, owned, async ({ act, runner, stored, before, logs }) => {
    for (const request of [
      { command: 'set_default', provider: 'openrouter', model: 'chosen/model' },
      { command: 'set_api_key', provider: 'openrouter', key: 'NEW-CANARY', makeDefault: true },
      { command: 'remove', provider: 'openrouter' },
      { command: 'oauth_start', provider: 'nous' },
    ]) {
      await expect(act(request)).rejects.toThrow('credentials_hermes_failed');
      expect(stored()).toEqual(before);
    }
    expect(runner['restartPlan']).toBeUndefined();
    expect(logs()).not.toContain('PRIVATE');
  });
}, 30000);

// Hermes checks its own session token before the online key check. v1.1.0 (new)
// also reads the request method and path there, v0.22.x (old) does not.
const addKey = { command: 'set_api_key', provider: 'openrouter', key: 'NEW-CANARY', makeDefault: false };
for (const check of ['new', 'old']) {
  for (const makeDefault of [false, true]) test(`a hand-started gateway adds a checked key with the ${check} token check makeDefault=${makeDefault}`, async () => {
    await withManualGateway('new', false, async ({ act, runner, stored, before, logs }) => {
      expect(await act({ ...addKey, makeDefault })).toEqual({ command: 'set_api_key', state: 'ok' });
      expect(JSON.parse(stored()[1]!).credential_pool.openrouter.map((row: { access_token: string }) => row.access_token)).toContain(addKey.key);
      if (makeDefault) expect(JSON.parse(stored()[0]!).model).toEqual({ provider: 'openrouter', default: 'stock/default-openrouter' });
      else expect(stored()[0]).toBe(before[0]!);
      const route = join(runner.env.HERMES_HOME!, 'checked-route.json');
      if (check === 'new') expect(JSON.parse(readFileSync(route, 'utf8'))).toEqual(['POST', '/api/providers/validate']);
      expect(logs()).not.toMatch(/NEW-CANARY|local-test-only|PRIVATE/);
    }, { CREDENTIALS_TEST_TOKEN_CHECK: check });
  }, 30000);

  for (const [refusal, code, env] of [
    ['a wrong session token', 'credentials_hermes_failed', { CREDENTIALS_TEST_SESSION_TOKEN: 'another-session' }],
    ['a refused key', 'credentials_key_rejected', { CREDENTIALS_TEST_VALIDATION: 'rejected' }],
    ['an unreachable provider', 'credentials_timed_out', { CREDENTIALS_TEST_VALIDATION: 'offline' }],
  ] as const) test(`${refusal} writes nothing with the ${check} token check`, async () => {
    await withManualGateway('new', false, async ({ act, stored, before, logs }) => {
      for (const request of [addKey, { ...addKey, makeDefault: true }]) {
        await expect(act(request)).rejects.toThrow(code);
        expect(stored()).toEqual(before);
      }
      expect(logs()).not.toMatch(/NEW-CANARY|local-test-only|another-session|PRIVATE/);
    }, { CREDENTIALS_TEST_TOKEN_CHECK: check, ...env });
  }, 30000);
}

// OpenRouter in both places Hermes stores keys, next to two other providers.
const row = (access_token: string, extra = {}) => ({ id: access_token.toLowerCase(), access_token, auth_type: 'api_key', source: 'manual', ...extra });
const others = { credential_pool: { zai: [row('PRIVATE-ZAI')], xai: [row('PRIVATE-XAI')] }, providers: { zai: { api_key: 'PRIVATE-ZAI-OLD' } } };
const storedKeys = JSON.stringify({
  credential_pool: { ...others.credential_pool, openrouter: [row('PRIVATE-APP', { unbound_connector_owned: true }), row('PRIVATE-TERMINAL'), row('PRIVATE-BROWSER', { source: 'manual:openrouter_pkce' })] },
  providers: { ...others.providers, openrouter: { api_key: 'PRIVATE-OLD-FORMAT' } },
});

// Stock 'hermes auth logout openrouter' exits 1 in every supported version.
async function removeOpenRouter(clear: string, body: (f: { result: Promise<any>; stored: () => string[]; before: string[]; logs: () => string; restarts: () => number }) => Promise<void>) {
  await withManualGateway('new', false, async ({ act, runner, stored, logs }) => {
    writeFileSync(join(runner.env.HERMES_HOME!, 'auth.json'), storedKeys);
    let restarts = 0;
    runner.restart = async () => { restarts++; };
    await body({ before: stored(), result: act({ command: 'remove', provider: 'openrouter' }), stored, logs, restarts: () => restarts });
    expect(logs()).not.toContain('PRIVATE');
  }, { CREDENTIALS_TEST_LOGOUT_REFUSED: '1', CREDENTIALS_TEST_CLEAR: clear });
}

test('removing OpenRouter deletes every key Hermes stores for it and nothing else', async () => {
  await removeOpenRouter('', async ({ result, stored, before, restarts }) => {
    expect(await result).toEqual({ command: 'remove', state: 'ok' });
    expect(JSON.parse(stored()[1]!)).toEqual(others);
    expect(stored()[0]).toBe(before[0]!);
    expect(restarts()).toBe(1);
  });
}, 30000);

test('a removal that Hermes cannot save changes nothing and starts no restart', async () => {
  await removeOpenRouter('failure', async ({ result, stored, before, logs, restarts }) => {
    await expect(result).rejects.toThrow('credentials_hermes_failed');
    expect(stored()).toEqual(before);
    expect(logs()).toContain('credentials_operation_failed');
    expect(restarts()).toBe(0);
  });
}, 30000);

for (const kept of ['credential_pool', 'providers']) test(`a removal that leaves the key in ${kept} is a failure`, async () => {
  await removeOpenRouter(kept, async ({ result, stored, logs, restarts }) => {
    await expect(result).rejects.toThrow('credentials_hermes_failed');
    expect(JSON.parse(stored()[1]!)[kept].openrouter).toBeDefined();
    expect(logs()).toContain('credentials_operation_failed');
    expect(restarts()).toBe(0);
  });
}, 30000);

for (const native of [false, true]) stockHermesTest(`stock ${native ? 'v0.22.5' : 'v0.22.2'} removal of OpenRouter deletes its stored keys and keeps .env and config`, async ({ python, upstream }) => {
  const dir = mkdtempSync(join(import.meta.dir, '.sweep-stock-remove-'));
  const files = { 'config.yaml': 'model:\n  provider: openrouter\n  default: old/model\n', '.env': 'OPENROUTER_API_KEY=PRIVATE-DOTENV\n' };
  for (const [name, text] of Object.entries({ ...files, 'auth.json': storedKeys })) writeFileSync(join(dir, name), text, { mode: 0o600 });
  const runner = new HermesCredentialsProcess('default', { hermes: stockHermesEntryPoint(dir, python), python,
    env: { PATH: Bun.env.PATH, HOME: dir, HERMES_HOME: dir, PYTHONPATH: upstream, PYTHONDONTWRITEBYTECODE: '1' } });
  try {
    await runner.remove('openrouter');
    const left = readFileSync(join(dir, 'auth.json'), 'utf8'), { credential_pool, providers } = JSON.parse(left);
    expect({ credential_pool, providers }).toEqual(others);
    expect(left).not.toMatch(/openrouter|PRIVATE-(APP|TERMINAL|BROWSER|OLD-FORMAT)/);
    for (const [name, text] of Object.entries(files)) expect(readFileSync(join(dir, name), 'utf8')).toBe(text);
    expect((await runner.status()).providers).toContainEqual({ provider: 'openrouter', auth: 'api_key' });
  } finally { await runner.close(); rmSync(dir, { recursive: true, force: true }); }
}, 30000, native);
