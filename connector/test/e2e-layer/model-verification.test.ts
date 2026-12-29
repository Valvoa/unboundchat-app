// SPDX-License-Identifier: MIT
import { afterEach, expect, test } from 'bun:test';
import { mkdtempSync, writeFileSync, rmSync, existsSync, readdirSync } from 'node:fs';
import { join } from 'node:path';
import { HermesCredentialsProcess } from '../../src/core/hermes-credentials-process';
import { credentialsHelper } from '../../src/core/hermes-credentials-helper';
import { stockHermesEntryPoint, stockHermesTest } from '../helpers/stock-hermes';
import { validateCredentialRequest, validateCredentialResult } from '../../../protocol/reference/ts/agent-credentials';

const roots: string[] = [];
afterEach(() => { for (const root of roots.splice(0)) rmSync(root, { recursive: true, force: true }); });

test('verify and status receipts enforce exact content-free wire shapes', () => {
  expect(() => validateCredentialRequest({ command: 'verify' })).not.toThrow();
  for (const body of [{ command: 'verify', key: 'private' }, { command: 'verify', provider: 'openrouter' }, { command: 'status', action_id: 'bad' }]) expect(() => validateCredentialRequest(body)).toThrow();
  for (const state of ['verified', 'auth_failed', 'no_credit', 'model_unavailable', 'rate_limited', 'provider_outage', 'unknown']) {
    const result = { command: 'verify', state, provider: 'openrouter', model: 'chosen/model' };
    expect(() => validateCredentialResult(result)).not.toThrow();
    expect(() => validateCredentialResult({ ...result, credential_revision: 'aa'.repeat(32) })).not.toThrow();
    expect(() => validateCredentialResult({ ...result, credential_revision: 'PRIVATE-NOT-A-REVISION' })).toThrow();
    expect(() => validateCredentialResult({ ...result, output: 'private' })).toThrow();
    expect(() => validateCredentialResult({ ...result, model: '$SECRET' })).toThrow();
  }
});

// Each stock transport has its own bounded test. Keeping all transports in one
// test makes Python startup costs consume the test deadline before the probe.
async function probeFixture({ python, upstream }: { python: string; upstream: string }, mode?: string, manualClock = false) {
  const root = mkdtempSync(join(import.meta.dir, '.model-verify-')); roots.push(root);
  let status = 200, calls = 0, delay = false;
  let now = 0;
  let deadline: { at: number; expire: () => void; cancelled: boolean } | undefined;
  let requestStarted!: () => void, releaseResponse!: () => void;
  const delayedRequest = new Promise<void>(resolve => { requestStarted = resolve; });
  const responseReleased = new Promise<void>(resolve => { releaseResponse = resolve; });
  let answer: any = { choices: [{ message: { content: 'PRIVATE-MODEL-OUTPUT' } }] };
  const requests: any[] = []; const paths: string[] = [];
  const server = Bun.serve({ hostname: '127.0.0.1', port: 0, fetch: async request => {
    calls++; requests.push(await request.json()); paths.push(new URL(request.url).pathname);
    if (delay) { requestStarted(); await responseReleased; }
    return Response.json(status === 200 ? answer : { error: { message: 'PRIVATE-PROVIDER-ERROR' } }, { status });
  } });
  const home = join(root, 'profile');
  const hermes = stockHermesEntryPoint(home, python);
  writeFileSync(join(home, 'config.yaml'), `model:\n  provider: openai-api\n  default: chosen/model\n  base_url: http://127.0.0.1:${server.port}/v1\n`);
  writeFileSync(join(home, '.env'), 'OPENAI_API_KEY=PRIVATE-VERIFY-KEY\n', { mode: 0o600 });
  const codes: string[] = [];
  let readyResolve: (() => void) | undefined;
  const guard = await Bun.file(new URL('../e2e/stock-model-verify.fixture.py', import.meta.url)).text();
  const runner = new HermesCredentialsProcess('default', { hermes, python,
    env: { PATH: Bun.env.PATH, HOME: home, HERMES_HOME: home, PYTHONPATH: upstream, PYTHONDONTWRITEBYTECODE: '1', ...(mode ? { UNBOUND_TEST_VERIFY_MODE: mode } : {}) },
    helper: guard + '\n' + credentialsHelper, log: code => {
      codes.push(code);
      if (code === 'credentials_verify_ready') { readyResolve?.(); readyResolve = undefined; }
    },
    ...(manualClock ? { scheduleTimeout: (expire: () => void, ms: number) => {
      // Only the explicit timeout scenario advances this clock. Real-answer
      // cases use production wall-clock budgets and the helper readiness frame.
      const scheduled = { at: now + ms, expire, cancelled: false };
      deadline = scheduled;
      return () => { scheduled.cancelled = true; };
    } } : {}) });
  return {
    runner, requests, paths, codes, delayedRequest,
    nextReady: () => new Promise<void>(resolve => { readyResolve = resolve; }),
    calls: () => calls,
    status: (value: number) => { status = value; },
    answer: (value: any) => { status = 200; answer = value; },
    delay: () => { delay = true; },
    deadline: () => deadline!,
    advance: (ms: number) => {
      now += ms;
      if (deadline && !deadline.cancelled && now >= deadline.at) deadline.expire();
    },
    stop: () => { delay = false; releaseResponse(); server.stop(true); },
    assertPrivate: () => {
      expect(existsSync(join(home, 'state.db'))).toBe(false);
      // Stock config loading creates an empty sessions directory, never a transcript.
      expect(readdirSync(join(home, 'sessions'), { recursive: true })).toEqual([]);
      expect(codes.join()).not.toMatch(/PRIVATE|ping|hi/);
    },
  };
}

for (const native of [false, true]) {
  const version = native ? 'v0.22.5' : 'v0.22.2';
  stockHermesTest(`stock ${version} one inference, classified errors, no user session`, async fixtures => {
    const f = await probeFixture(fixtures, undefined, true);
    try {
      for (const [code, state] of [[200, 'verified'], [401, 'auth_failed'], [403, 'auth_failed'], [402, 'no_credit'], [404, 'model_unavailable'], [429, 'rate_limited'], [500, 'provider_outage']] as const) {
        f.status(code); const before = f.calls();
        expect(await f.runner.verify()).toMatchObject({ command: 'verify', state, provider: 'openai-api', model: 'chosen/model' });
        expect(f.calls() - before).toBe(1);
        expect(f.requests.at(-1).model).toBe('chosen/model');
        expect(f.requests.at(-1).max_tokens ?? f.requests.at(-1).max_output_tokens).toBeLessThanOrEqual(16);
        if (f.requests.at(-1).input) expect(f.requests.at(-1).store).toBe(false);
      }
      f.delay(); const before = f.calls(); const logsBefore = f.codes.length;
      let settled = false;
      const ready = f.nextReady();
      const verification = f.runner.verify().finally(() => { settled = true; });
      await Promise.all([f.delayedRequest, ready]);
      const deadline = f.deadline();
      // agent_credentials_v1 documents a 14-second helper deadline. Advance
      // that production-scheduled budget, excluding the separate status call
      // and host-dependent Python startup. No wall-clock allowance is needed.
      expect(deadline.at).toBe(14000);
      f.advance(deadline.at - 1);
      expect(settled).toBe(false);
      expect(deadline.cancelled).toBe(false);
      f.advance(1);
      expect((await verification).state).toBe('unknown');
      expect(deadline.cancelled).toBe(true);
      // The HTTP/coroutine timeouts also return unknown. Require the runner's
      // own timeout diagnostic so those cannot mask a missing process deadline.
      expect(f.codes.slice(logsBefore)).toContain('credentials_verify_timed_out');
      expect(f.calls() - before).toBe(1);
      f.stop();
      expect((await f.runner.verify()).state).toBe('provider_outage');
      f.assertPrivate();
    } finally { f.stop(); }
  }, 90000, native);

  for (const [mode, payload, cap] of [
    ['chat_completions', { error: null, choices: [{ message: { content: 'PRIVATE-ANSWER' } }] }, 1],
    ['codex_responses', { error: null, output: [{ type: 'message', content: [{ type: 'output_text', text: 'PRIVATE-ANSWER' }] }] }, 16],
    ['anthropic_messages', { content: [{ type: 'text', text: 'PRIVATE-ANSWER' }] }, 1],
  ] as const) for (const scenario of ['answer', 'error field', 'revision'] as const) {
    stockHermesTest(`stock ${version} ${mode} real answers and empty bodies: ${scenario}`, async fixtures => {
      const f = await probeFixture(fixtures, mode);
      try {
        f.answer(scenario === 'error field' ? { ...payload, error: { message: 'insufficient credit model_not_found' } } : payload);
        if (scenario === 'revision') {
          // Stock discovers/persists an environment credential on first use.
          // Compare revisions after that initialization, as the original case did.
          expect((await f.runner.verify()).state).toBe('verified');
          expect(f.calls()).toBe(1);
        }
        const before = f.calls();
        const current = scenario === 'revision' ? await f.runner.status() : undefined;
        const result = await f.runner.verify();
        expect(result.state).toBe('verified');
        expect(f.codes).toContain('credentials_verify_ready');
        expect(f.calls() - before).toBe(1);
        expect(f.paths.at(-1)).toBe(mode === 'codex_responses' ? '/v1/responses' : mode === 'anthropic_messages' ? '/v1/messages' : '/v1/chat/completions');
        expect(f.requests.at(-1).max_tokens ?? f.requests.at(-1).max_output_tokens).toBe(cap);
        if (mode === 'codex_responses') expect(f.requests.at(-1).store).toBe(false);
        if (current) expect(result.credential_revision).toBe(current.credential_revision);
        f.assertPrivate();
      } finally { f.stop(); }
    }, 90000, native);
  }

  // Each empty response is independent. A separate fixture/case keeps repeated
  // stock interpreter startup from consuming one aggregate content-test budget.
  for (const [shape, empty] of [
    ['missing', { error: null }],
    ['chat', { choices: [{ message: { content: '  ' } }] }],
    ['messages', { content: [{ type: 'text', text: '  ' }] }],
    ['responses', { output: [{ content: [{ type: 'output_text', text: '' }] }] }],
  ] as const) for (const mode of ['chat_completions', 'codex_responses', 'anthropic_messages']) {
    stockHermesTest(`stock ${version} ${mode} real answers and empty bodies: ${shape}`, async fixtures => {
      const f = await probeFixture(fixtures, mode);
      try {
        f.answer(empty);
        const before = f.calls();
        expect((await f.runner.verify()).state).toBe('unknown');
        expect(f.calls() - before).toBe(1);
        f.assertPrivate();
      } finally { f.stop(); }
    }, 90000, native);
  }
}
