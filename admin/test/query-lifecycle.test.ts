// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { afterEach, test } from 'node:test';
// @ts-expect-error -- Bun supplies module mocking without @types/bun.
import { expect, mock } from 'bun:test';
import * as client from '../lib/api/client';

// Module mocks must not replace React in the rest of the admin suite.
if (process.env.ADMIN_QUERY_LIFECYCLE_CHILD !== '1') {
  test('query lifecycle (isolated module mocks)', () => {
    const run = spawnSync(process.execPath, ['test', import.meta.filename], {
      timeout: 15_000,
      env: { ...process.env, ADMIN_QUERY_LIFECYCLE_CHILD: '1' },
      encoding: 'utf8',
    });
    assert.equal(run.status, 0, run.stdout + run.stderr);
  });
} else {
  // Exercise the hook's render/effect lifecycle without adding a DOM dependency.
  let states: unknown[] = [];
  let cursor = 0;
  let changed = false;
  let effects: { deps: unknown[]; cleanup?: () => void }[] = [];
  let effectCursor = 0;
  let pending: (() => void)[] = [];
  const react = await import('react');
  mock.module('react', () => ({
    ...react,
    useState(initial: unknown) {
      const slot = cursor++;
      if (!(slot in states)) states[slot] = initial;
      return [states[slot], (next: unknown) => {
        const value = typeof next === 'function' ? next(states[slot]) : next;
        if (!Object.is(value, states[slot])) { states[slot] = value; changed = true; }
      }];
    },
    useCallback: (callback: unknown) => callback,
    useEffect(run: () => (() => void) | undefined, deps: unknown[]) {
      const slot = effectCursor++;
      const prior = effects[slot];
      if (!prior || deps.some((value, index) => !Object.is(value, prior.deps[index]))) {
        pending.push(() => { prior?.cleanup?.(); effects[slot] = { deps, cleanup: run() }; });
      }
    },
  }));
  // The harness drives repeated renders; it is not a React component.
  const { useAdminQuery: runQueryHook } = await import('../lib/hooks/use-admin-query');
  const read = (value: unknown) => value as { count: number };
  function render(url: string | null) {
    let result;
    do {
      changed = false; cursor = 0; effectCursor = 0; pending = [];
      result = runQueryHook(url, read);
    } while (changed);
    pending.forEach(run => run());
    return result;
  }
  const originalFetch = globalThis.fetch;
  const originalInfo = console.info;
  const originalTimeout = globalThis.setTimeout;
  let events: Record<string, unknown>[] = [];
  afterEach(() => {
    effects.forEach(effect => effect.cleanup?.());
    states = []; effects = []; pending = []; events = [];
    globalThis.fetch = originalFetch; console.info = originalInfo;
    globalThis.setTimeout = originalTimeout;
  });
  function diagnostics() {
    console.info = (event) => { events.push(event); };
  }
  const flush = async () => { for (let i = 0; i < 20; i++) await Promise.resolve(); };
  function heldFetch() {
    const requests: { signal: AbortSignal | null | undefined; resolve: (response: Response) => void }[] = [];
    globalThis.fetch = mock((_input: RequestInfo | URL, init?: RequestInit) => new Promise<Response>(resolve => {
      requests.push({ signal: init?.signal, resolve });
    })) as typeof fetch;
    return requests;
  }

  test('URL changes clear retained data, failed refreshes retain only same-URL data', async () => {
    diagnostics(); const requests = heldFetch();
    render('/accounts?days=30'); requests[0].resolve(Response.json({ count: 30 })); await flush();
    let query = render('/accounts?days=30'); expect(query.data).toEqual({ count: 30 });
    query.reload(); query = render('/accounts?days=30');
    expect(query.data).toEqual({ count: 30 });
    requests[1].resolve(Response.json({ error: 'RPC_FAILED' }, { status: 500 })); await flush();
    query = render('/accounts?days=30'); expect(query.error?.code).toBe('RPC_FAILED');
    expect(query.data).toEqual({ count: 30 });
    query = render('/accounts?days=180'); expect(query.data).toBeNull(); expect(query.error).toBeNull();
    requests[2].resolve(Response.json({ error: 'RPC_FAILED' }, { status: 500 })); await flush();
    query = render('/accounts?days=180'); expect(query.loading).toBe(false);
    expect(query.data).toBeNull(); expect(query.error?.code).toBe('RPC_FAILED');
    expect(render(null).data).toBeNull();
  });

  test('cleanup aborts obsolete reads and ignores late completion, including unmount', async () => {
    diagnostics(); const requests = heldFetch();
    render('/old'); render('/new');
    expect(requests[0].signal?.aborted).toBe(true);
    requests[1].resolve(Response.json({ count: 180 })); await flush();
    requests[0].resolve(Response.json({ count: 30 })); await flush();
    expect(render('/new').data).toEqual({ count: 180 });
    render('/pending'); effects.forEach(effect => effect.cleanup?.());
    expect(requests[2].signal?.aborted).toBe(true); await flush();
    expect(events.some(event => event.event === 'admin.read.cancelled' && event.errorCode === 'REQUEST_CANCELLED')).toBe(true);
  });

  for (const phase of ['fetch', 'body']) test(`read deadline bounds stalled ${phase} and logs safe timeout`, async () => {
    diagnostics();
    let expire: (() => void) | undefined;
    globalThis.setTimeout = ((callback: () => void, delay: number) => {
      if (delay === 30_000) { expire = callback; return originalTimeout(() => {}, 1000); }
      return originalTimeout(callback, delay);
    }) as typeof setTimeout;
    let signal: AbortSignal | null | undefined;
    globalThis.fetch = mock((_input: RequestInfo | URL, init?: RequestInit) => {
      signal = init?.signal;
      return phase === 'fetch' ? new Promise<Response>(() => {})
        : Promise.resolve(new Response(new ReadableStream({ start(controller) { controller.enqueue(new TextEncoder().encode('{')); } })));
    }) as typeof fetch;
    const outcome = client.fetchAdminJson('/private?token=SECRET').catch(error => error);
    await flush(); expire?.();
    const result: unknown = await Promise.race([outcome, new Promise(resolve => originalTimeout(() => resolve('still loading'), 50))]);
    expect(result).toBeInstanceOf(client.AdminApiError);
    expect((result as client.AdminApiError).code).toBe('READ_TIMEOUT'); expect(signal?.aborted).toBe(true);
    expect(events.some(event => event.event === 'admin.read.timedOut' && event.errorCode === 'READ_TIMEOUT' && event.errorType === 'AdminApiError')).toBe(true);
    expect(JSON.stringify(events)).not.toContain('SECRET');
  });

  test('caller cancellation covers body reading and mutation calls have no read deadline or retries', async () => {
    diagnostics(); let calls = 0;
    globalThis.fetch = mock(() => { calls++; return Promise.resolve(new Response(new ReadableStream())); }) as typeof fetch;
    const controller = new AbortController();
    const outcome = client.fetchAdminJson('/read', { signal: controller.signal }).catch(error => error);
    await flush(); controller.abort();
    const result: unknown = await Promise.race([outcome, new Promise(resolve => originalTimeout(() => resolve('still loading'), 50))]);
    expect((result as client.AdminApiError).code).toBe('REQUEST_CANCELLED'); expect(calls).toBe(1);
    let timers = 0;
    globalThis.setTimeout = ((...args: Parameters<typeof setTimeout>) => { timers++; return originalTimeout(...args); }) as typeof setTimeout;
    globalThis.fetch = mock(() => { calls++; return Promise.resolve(Response.json({ ok: true })); }) as typeof fetch;
    expect(await client.fetchAdminJson('/mutation', { method: 'POST' })).toEqual({ ok: true });
    expect(timers).toBe(0); expect(calls).toBe(2);
  });

  test('a stalled hook read exits loading, exposes retry state, then recovers', async () => {
    diagnostics(); const requests = heldFetch();
    let expire: (() => void) | undefined;
    globalThis.setTimeout = ((callback: () => void, delay: number) => {
      if (delay === 30_000) { expire = callback; return originalTimeout(() => {}, 1000); }
      return originalTimeout(callback, delay);
    }) as typeof setTimeout;
    expect(render('/stalled').loading).toBe(true);
    expire?.(); await flush();
    let query = render('/stalled');
    expect(query.loading).toBe(false); expect(query.error?.code).toBe('READ_TIMEOUT');
    expect(query.data).toBeNull();
    query.reload(); query = render('/stalled');
    expect(query.loading).toBe(true); expect(query.error).toBeNull();
    requests[1].resolve(Response.json({ count: 1 })); await flush();
    query = render('/stalled'); expect(query.data).toEqual({ count: 1 });
    expect(query.loading).toBe(false); expect(query.error).toBeNull();
  });

  test('already-cancelled reads never dispatch; network failures have safe diagnostics', async () => {
    diagnostics(); let calls = 0;
    globalThis.fetch = mock(() => { calls++; throw new Error('SECRET transport detail'); }) as typeof fetch;
    const controller = new AbortController(); controller.abort('SECRET reason');
    await expect(client.fetchAdminJson('/private', { signal: controller.signal })).rejects.toMatchObject({ code: 'REQUEST_CANCELLED' });
    expect(calls).toBe(0);
    await expect(client.fetchAdminJson('/private')).rejects.toMatchObject({ code: 'NETWORK_ERROR' });
    expect(calls).toBe(1);
    expect(events.some(event => event.event === 'admin.read.failed' && event.errorCode === 'NETWORK_ERROR')).toBe(true);
    expect(JSON.stringify(events)).not.toContain('SECRET');
  });

  test('terminal diagnostics allowlist server codes and correlate each read', async () => {
    diagnostics();
    globalThis.fetch = mock(() => Promise.resolve(Response.json({ error: 'PRIVATE_CONTENT_SENTINEL' }, { status: 500 }))) as typeof fetch;
    await expect(client.fetchAdminJson('/private')).rejects.toMatchObject({ code: 'PRIVATE_CONTENT_SENTINEL' });
    expect(events).toHaveLength(2);
    expect(events[0].event).toBe('admin.read.started');
    expect(events[1]).toMatchObject({ event: 'admin.read.failed', operationId: events[0].operationId, errorCode: 'ADMIN_REQUEST_FAILED' });
    expect(typeof events[1].durationMs).toBe('number');
    expect(JSON.stringify(events)).not.toContain('PRIVATE_CONTENT_SENTINEL');
  });
}
