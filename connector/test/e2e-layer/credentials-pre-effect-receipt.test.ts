// SPDX-License-Identifier: MIT
import { afterEach, beforeEach, expect, test } from 'bun:test';
import { mkdtempSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { DeliveryStore } from '../../src/core/store';
import { E2EStore } from '../../src/e2e/store';
import { createIdentity } from '../../src/e2e/pairing';
import { hex, random } from '../../src/e2e/crypto';
import { signList } from '../../src/e2e/wire';
import { AgentCredentials } from '../../src/e2e/agent-credentials';
import type { CredentialsProcess } from '../../src/core/hermes-credentials-process';

// A command refused before its first possible change leaves no receipt, so the
// next explicit tap with the same action ID runs once. Fake process only.
let dir: string, core: DeliveryStore, store: E2EStore, binding: string, service: AgentCredentials;
let process: CredentialsProcess, now: number;
const a = createIdentity(true), b = createIdentity(true), connector = createIdentity();
const effects = ['setKey', 'remove', 'setDefault', 'verify', 'restart', 'oauth'] as const;
let calls: Record<typeof effects[number], number>;
const providerList = [
  { provider: 'openrouter', auth_types: ['api_key'] as ('api_key' | 'oauth')[], remote_oauth: false, oauth_unavailable_code: null },
  { provider: 'nous', auth_types: ['oauth'] as ('api_key' | 'oauth')[], remote_oauth: true, oauth_unavailable_code: null },
];
const setDefault = { command: 'set_default', provider: 'openrouter', model: 'chosen/model' };
const remove = { command: 'remove', provider: 'openrouter' };
const keyDefault = { command: 'set_api_key', provider: 'openrouter', key: 'fake-value-one', makeDefault: true };
const keyOnly = { command: 'set_api_key', provider: 'openrouter', key: 'fake-value-two', makeDefault: false };
const verify = { command: 'verify' };
const oauthStart = { command: 'oauth_start', provider: 'nous' };
const notFound = { state: 'not_found', result: null, code: null };
const unknown = { state: 'unknown', result: null, code: null };

beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), 'connector-pre-effect-'));
  core = new DeliveryStore(join(dir, 'connector')); binding = core.createBinding('default').binding.id;
  store = new E2EStore(core.db, new Uint8Array(32).fill(17));
  const body = { v: 1 as const, binding, epoch: 1, owner_key: hex(a.device.sign_key ? Buffer.from(a.device.sign_key, 'hex') : new Uint8Array()), previous: '00'.repeat(32), connector: connector.device, devices: [a.device, b.device].sort((x, y) => x.id < y.id ? -1 : 1) };
  store.install(signList(body, 'owner', a.signing), a.device.sign_key);
  now = Date.now(); calls = { setKey: 0, remove: 0, setDefault: 0, verify: 0, restart: 0, oauth: 0 };
  process = {
    providers: async () => providerList,
    status: async () => ({ command: 'status', providers: [], default_provider: null, default_model: null }),
    verify: async () => { calls.verify++; return { command: 'verify', state: 'verified', provider: 'openrouter', model: 'chosen/model' }; },
    setKey: async () => { calls.setKey++; }, setDefault: async () => { calls.setDefault++; }, remove: async () => { calls.remove++; },
    prepareRestart: async () => {}, restart: async () => { calls.restart++; },
    oauth: () => { calls.oauth++; throw Error('credentials_hermes_failed'); },
  };
  service = new AgentCredentials(core, store, binding, process, () => now);
});
afterEach(async () => { await service.close(); store.destroy(); core.close(); rmSync(dir, { recursive: true, force: true }); });

const id = () => hex(random(16));
// Each command spends rate budget; 2.5 s per call keeps every case under 30/min
// while a sign-in (10 min at most) stays live.
function call(r: unknown, request = id(), sender = a.device.id, on = service) { now += 2500; return on.handle(sender, request, r); }
async function action(request: string, sender = a.device.id) { return (await call({ command: 'status', action_id: request }, id(), sender)).action; }
const receiptRow = (sender: string, request: string) => core.db.query('SELECT revision, sealed FROM e2e_state WHERE binding=? AND kind=? AND id=?').get(binding, 'credentials_receipt', `${sender}_${request}`);
const snapshot = () => ({ ...calls });
const fail = (method: 'setKey' | 'remove' | 'setDefault' | 'verify') => { (process as any)[method] = async () => { calls[method]++; throw Error('credentials_hermes_failed'); }; };

/** Starts a sign-in that stays pending; the returned function ends it and waits until it settled. */
async function liveSignIn(): Promise<() => Promise<void>> {
  let finish!: () => void, abort!: (e: Error) => void;
  process.oauth = () => {
    calls.oauth++;
    const done = new Promise<void>((resolve, reject) => { finish = resolve; abort = reject; });
    return { challenge: Promise.resolve({ verification_uri: 'https://example.test/device', user_code: 'ABCD', expires_in: 600 }), done, cancel: async () => { abort(Error('credentials_cancelled')); } };
  };
  const { session } = await call(oauthStart);
  return async () => {
    finish();
    for (let i = 0; i < 100; i++) {
      const poll = await call({ command: 'oauth_poll', session });
      if (poll.state !== 'pending') { expect(poll.state).toBe('ok'); return; }
      await Bun.sleep(1);
    }
    throw Error('sign-in did not settle');
  };
}

test('busy refusals leave no receipt and the next tap with the same ID runs once', async () => {
  const end = await liveSignIn();
  const refused = [setDefault, remove, keyDefault, keyOnly, verify, oauthStart].map(r => ({ r, request: id() }));
  for (const { r, request } of refused) {
    await expect(call(r, request)).rejects.toThrow('credentials_busy');
    expect(await action(request)).toEqual(notFound);
  }
  expect(calls).toEqual({ setKey: 0, remove: 0, setDefault: 0, verify: 0, restart: 0, oauth: 1 });
  await end();
  const settled = snapshot();
  expect(await call(setDefault, refused[0]!.request)).toEqual({ command: 'set_default', state: 'ok' });
  expect(calls.setDefault - settled.setDefault).toBe(1); expect(calls.restart - settled.restart).toBe(1);
  expect((await call(verify, refused[4]!.request)).state).toBe('verified');
  expect(calls.verify - settled.verify).toBe(1);
});

test('failures before any change leave no receipt and the same ID then runs once', async () => {
  for (const method of ['providers', 'prepareRestart'] as const) {
    const original = process[method];
    (process as any)[method] = async () => { throw Error('credentials_hermes_failed'); };
    const request = id(), before = snapshot();
    await expect(call(setDefault, request)).rejects.toThrow('credentials_hermes_failed');
    expect(await action(request)).toEqual(notFound);
    expect(calls).toEqual(before);
    (process as any)[method] = original;
    expect(await call(setDefault, request)).toEqual({ command: 'set_default', state: 'ok' });
    expect(calls.setDefault - before.setDefault).toBe(1); expect(calls.restart - before.restart).toBe(1);
  }
  const cancel = id();
  await expect(call({ command: 'oauth_cancel', session: 'a'.repeat(32) }, cancel)).rejects.toThrow('credentials_session_unavailable');
  expect(await action(cancel)).toEqual(notFound);
});

test('control: an operation that started stays unknown and never runs twice', async () => {
  fail('setKey'); fail('remove'); fail('setDefault'); fail('verify');
  const started = [[keyDefault, 'setKey'], [remove, 'remove'], [setDefault, 'setDefault'], [verify, 'verify'], [oauthStart, 'oauth']] as const;
  const requests: string[] = [];
  for (const [r, method] of started) {
    const request = id(); requests.push(request);
    await expect(call(r, request)).rejects.toThrow('credentials_hermes_failed');
    expect(await action(request)).toEqual(unknown);
    await expect(call(r, request)).rejects.toThrow('credentials_outcome_unknown');
    expect(calls[method]).toBe(1);
  }
  expect(calls.restart).toBe(0);
  const end = await liveSignIn();
  for (const [i, [r]] of started.entries()) await expect(call(r, requests[i])).rejects.toThrow('credentials_outcome_unknown');
  expect(calls).toEqual({ setKey: 1, remove: 1, setDefault: 1, verify: 1, restart: 0, oauth: 2 });
  await end();
});

test('control: a refusal for one device never reads into or changes another device receipt', async () => {
  const request = id();
  fail('setDefault');
  await expect(call(setDefault, request, a.device.id)).rejects.toThrow('credentials_hermes_failed');
  process.setDefault = async () => { calls.setDefault++; };
  const row = receiptRow(a.device.id, request);
  expect(row).not.toBeNull();
  const end = await liveSignIn();
  await expect(call(setDefault, request, b.device.id)).rejects.toThrow('credentials_busy');
  expect(await action(request, a.device.id)).toEqual(unknown);
  expect(receiptRow(a.device.id, request)).toEqual(row);
  expect(await action(request, b.device.id)).toEqual(notFound);
  await end();
  const settled = snapshot();
  expect(await call(setDefault, request, b.device.id)).toEqual({ command: 'set_default', state: 'ok' });
  expect(calls.setDefault - settled.setDefault).toBe(1);
  expect(await action(request, a.device.id)).toEqual(unknown);
  expect(receiptRow(a.device.id, request)).toEqual(row);
});

test('control: an existing started receipt is never removed or rewritten', async () => {
  const request = id();
  store.put(binding, 'credentials_receipt', `${a.device.id}_${request}`, { fingerprint: store.fingerprint(setDefault), state: 'started' });
  const row = receiptRow(a.device.id, request);
  const end = await liveSignIn();
  await expect(call(setDefault, request)).rejects.toThrow('credentials_outcome_unknown');
  await end();
  const settled = snapshot();
  await expect(call(setDefault, request)).rejects.toThrow('credentials_outcome_unknown');
  expect(receiptRow(a.device.id, request)).toEqual(row);
  expect(calls).toEqual(settled); expect(calls.setDefault).toBe(0);
});

test('control: two services on one store run one action ID once', async () => {
  let release!: () => void, reached = false;
  const held = new Promise<void>(resolve => { release = resolve; });
  const first = new AgentCredentials(core, store, binding, { ...process, providers: async () => { reached = true; await held; return providerList; } }, () => now);
  try {
    const request = id();
    const outcome = (p: Promise<any>) => p.then(ok => ({ ok }), error => ({ error: (error as Error).message }));
    const pending = outcome(call(setDefault, request, a.device.id, first));
    for (let i = 0; !reached && i < 100; i++) await Bun.sleep(1);
    expect(reached).toBe(true);
    const second = await outcome(call(setDefault, request));
    release();
    const results = [await pending, second];
    expect(results.filter(r => 'ok' in r)).toEqual([{ ok: { command: 'set_default', state: 'ok' } }]);
    expect(results.filter(r => 'error' in r)).toEqual([{ error: 'credentials_outcome_unknown' }]);
    expect(calls.setDefault).toBe(1); expect(calls.restart).toBe(1);
    expect((await action(request)).state).toBe('done');
    expect(core.logs(200).join()).toContain('credentials_outcome_unknown');
  } finally { release(); await first.close(); }
});
