// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { afterEach, test } from 'node:test';
import { Children, isValidElement, type ReactNode } from 'react';
import type { ComponentProps } from 'react';
import type ConfirmDialog from '../components/confirm-dialog';
import { AdminApiError } from '../lib/api/client';
// @ts-expect-error -- Bun supplies module mocking without @types/bun.
import { mock } from 'bun:test';

// Module mocks must not replace React in the rest of the admin suite.
if (process.env.ADMIN_DELETION_LIFECYCLE_CHILD !== '1') {
  test('deletion lifecycle (isolated module mocks)', () => {
    const run = spawnSync(process.execPath, ['test', import.meta.filename], {
      timeout: 15_000,
      env: { ...process.env, ADMIN_DELETION_LIFECYCLE_CHILD: '1' },
      encoding: 'utf8',
    });
    assert.equal(run.status, 0, run.stdout + run.stderr);
  });
} else {
  // Execute the real page export and its dialog handler without rendering unrelated UI.
  // The transport deliberately ignores abort, as a response may already be queued.
  const react = await import('react');
  let updates: unknown[] = [];
  let cleanup = () => {};
  const navigations: string[] = [];
  mock.module('react', () => ({
    ...react,
    useState: (value: unknown) => [value, (next: unknown) => updates.push(next)],
    useRef: (value: unknown) => ({ current: value }),
    useReducer: (_reducer: unknown, initial: unknown) => [initial, () => {}],
    useEffect: (effect: () => () => void) => { cleanup = effect(); },
  }));
  mock.module('next/navigation', () => ({
    useParams: () => ({ userId: 'account-id' }),
    useRouter: () => ({ push: (path: string) => navigations.push(path) }),
  }));
  mock.module('@/lib/hooks/use-admin-query', () => ({
    useAdminQuery: (url: string) => ({ data: url.startsWith('/api/supabase/user-detail?') ? {
      user: { user_id: 'account-id', email: 'target@example.invalid' },
      subscription: { bucket: 'free' },
    } : null }),
  }));
  mock.module('@/lib/hooks/use-now', () => ({ useNow: () => 0 }));
  const { default: UserDetailPage } = await import('../app/dashboard/users/[userId]/page');
  const { default: Dialog } = await import('../components/confirm-dialog');
  function deleteDialog(node: ReactNode): ComponentProps<typeof ConfirmDialog> | undefined {
    for (const child of Children.toArray(node)) {
      if (!isValidElement<ComponentProps<typeof ConfirmDialog>>(child)) continue;
      if (child.type === Dialog && child.props.destructive) return child.props;
      const found = deleteDialog(child.props.children);
      if (found) return found;
    }
  }
  const originalFetch = globalThis.fetch;
  const originalTimeout = globalThis.setTimeout;
  const originalClearTimeout = globalThis.clearTimeout;
  const originalConsole = { info: console.info, warn: console.warn, error: console.error };
  afterEach(() => {
    cleanup();
    globalThis.fetch = originalFetch;
    globalThis.setTimeout = originalTimeout;
    globalThis.clearTimeout = originalClearTimeout;
    Object.assign(console, originalConsole);
  });
  function harness(stalledBody = false) {
    const timers = new Map<number, { callback: () => void; delay: number }>();
    updates = [];
    navigations.length = 0;
    const logs: unknown[] = [];
    const requests: RequestInit[] = [];
    const replies: Array<{ resolve: (value: unknown) => void; reject: (error: unknown) => void }> = [];
    let timerId = 0;
    globalThis.fetch = ((_url: RequestInfo | URL, init: RequestInit) => {
      requests.push(init);
      const body = new Promise((resolve, reject) => replies.push({ resolve, reject }));
      return stalledBody
        ? Promise.resolve({ status: 200, ok: true, json: () => body } as Response)
        : body.then(value => Response.json(value));
    }) as typeof fetch;
    globalThis.setTimeout = ((callback: () => void, delay: number) => {
      timers.set(++timerId, { callback, delay });
      return timerId;
    }) as unknown as typeof setTimeout;
    globalThis.clearTimeout = ((id: number) => timers.delete(id)) as unknown as typeof clearTimeout;
    console.info = console.warn = console.error = (value: unknown) => { logs.push(value); };
    const dialog = deleteDialog(UserDetailPage());
    assert.ok(dialog, 'The real page must wire its deletion handler to the dialog');
    return { handleDelete: dialog.onConfirm, timers, updates, logs, navigations, requests, replies, unmount: () => cleanup() };
  }
  const completed = { success: true, status: 'completed', operation_id: 'operation-id' };
  async function flush() { for (let i = 0; i < 12; i++) await Promise.resolve(); }

  test('late completion after leaving the page never navigates or updates state', async () => {
    const h = harness();
    const running = h.handleDelete();
    h.unmount();
    const count = h.updates.length;
    h.replies[0].resolve(completed);
    await running;
    assert.deepEqual(h.navigations, []);
    assert.equal(h.updates.length, count);
    assert.equal(h.requests[0].signal?.aborted, true);
    assert.match(JSON.stringify(h.logs), /cancelled/);
  });

  test('a stalled request settles at its deadline and a retry reconciles the same account', async () => {
    const h = harness();
    const running = h.handleDelete();
    assert.equal(h.timers.size, 1, 'Each request needs a deadline, including body parsing');
    const deadline = [...h.timers.values()][0];
    assert.ok(deadline.delay > 0 && deadline.delay <= 30_000);
    deadline.callback();
    await running;
    assert.equal(h.requests[0].signal?.aborted, true);
    assert.ok(h.updates.some((value: unknown) => value instanceof AdminApiError));
    assert.equal(h.updates.at(-1), false, 'Dialog must stop being busy');
    assert.match(JSON.stringify(h.logs), /timedOut/);
    const count = h.updates.length;
    h.replies[0].resolve(completed);
    await flush();
    assert.equal(h.updates.length, count);
    assert.deepEqual(h.navigations, []);
    const retry = h.handleDelete();
    assert.equal(h.requests[1].body, h.requests[0].body);
    h.replies[1].resolve(completed);
    await retry;
    assert.deepEqual(h.navigations, ['/dashboard/users']);
    assert.equal(h.timers.size, 0);
  });

  test('leaving during a pending server phase cancels the delay without another POST', async () => {
    const h = harness();
    const running = h.handleDelete();
    h.replies[0].resolve({ success: false, pending: true, status: 'hermes', retry_after_seconds: 2 });
    await flush();
    h.unmount();
    await running;
    assert.equal(h.requests.length, 1);
    assert.equal(h.timers.size, 0);
  });

  test('transport failure reports a safe error and a structured terminal event', async () => {
    const h = harness();
    const running = h.handleDelete();
    h.replies[0].reject(new Error('private-content-sentinel'));
    await running;
    assert.match(JSON.stringify(h.logs), /failed/);
    assert.doesNotMatch(JSON.stringify(h.logs), /private-content-sentinel/);
    assert.equal(h.timers.size, 0);
  });


  test('the deadline also bounds a response whose JSON body never settles', async () => {
    const h = harness(true);
    const running = h.handleDelete();
    await flush();
    assert.equal(h.timers.size, 1);
    [...h.timers.values()][0].callback();
    await running;
    assert.match(JSON.stringify(h.logs), /timedOut/);
    assert.equal(h.updates.at(-1), false);
    h.replies[0].resolve(completed);
    await flush();
    assert.deepEqual(h.navigations, []);
    assert.equal(h.timers.size, 0);
  });
}
