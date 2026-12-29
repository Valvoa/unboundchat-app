// SPDX-License-Identifier: MIT
import { test, expect } from 'bun:test';
import { execFileSync, spawnSync } from 'node:child_process';
import { selectCases } from './selectors.mjs';
import { createFixtureServer } from './server.mjs';

const runner = new URL('./run-regressions.mjs', import.meta.url).pathname;
const list = (...args) => JSON.parse(execFileSync(process.execPath, [runner, '--list-cases', ...args], { encoding: 'utf8' }));
// Independent baseline: all nine checks in the pre-split whole-suite runner.
const legacyNames = [
  'column: delayed 30→7→0→7 with hovered and keyboard cursor',
  'trend: delayed 30→7→0→7 with hovered and keyboard cursor',
  'pager: last page shrink, zero reset, valid refresh preserved',
  'drawer: modal keyboard/background/escape, close/backdrop, resize/unmount',
  'drawer: dark, reduced motion, 200% root font/spacing and prior scroll state',
  'health: retained successful query becomes unknown during failed refresh, then recovers',
  'logs: UI forwards exact null group and original UTC dates',
  'logs: invalid closed tuple never broadens a request',
  'website: Windows is Store-only, Android and Linux keep supported direct channels',
];
const selectors = ['chart-column', 'chart-trend', 'pager', 'drawer', 'drawer-variants', 'health', 'logs-exact', 'logs-invalid', 'website-download'];

test('whole-suite inventory retains every legacy check and stable ID', () => {
  expect(list()).toEqual(selectors.map((id, i) => ({ id, name: legacyNames[i] })));
});

test('union of exact singleton selectors equals the whole suite without duplicates', () => {
  expect(selectors.flatMap(id => list(`--cases=${id}`))).toEqual(list());
});

test('batches preserve suite order and partition the complete inventory', () => {
  expect([
    ...list('--cases=pager,chart-trend,chart-column'),
    ...list('--cases=drawer,drawer-variants'),
    ...list('--cases=health,logs-exact,logs-invalid,website-download'),
  ]).toEqual(list());
});

test('empty, unknown, duplicate and malformed selectors fail closed before browser setup', () => {
  for (const args of [['--cases='], ['--cases=missing'], ['--cases=health,health'], ['--cases=health,'], ['--cases=health', '--cases=pager'], ['--cases', 'health'], ['--typo']]) {
    const result = spawnSync(process.execPath, [runner, '--list-cases', ...args], { encoding: 'utf8' });
    expect(result.status).not.toBe(0);
    expect(result.stderr).toContain('Unknown');
  }
  expect(() => selectCases([{ id: 'health' }, { id: 'health' }], [])).toThrow('unique');
  expect(() => selectCases([], [])).toThrow('nonempty');
});

test('concurrent servers own health response, port and shutdown independently', async () => {
  const options = { root: process.cwd(), output: process.cwd(), healthyHealth: { state: 'healthy' } };
  const first = createFixtureServer(options);
  const second = createFixtureServer(options);
  const health = state => fetch(`http://127.0.0.1:${state.server.port}/fixture-health`);
  let release;
  let entered;
  const pending = new Promise(resolve => { entered = resolve; });
  try {
    expect(first.server.port).not.toBe(second.server.port);
    first.setHealthResponse(() => new Promise(resolve => { release = resolve; entered(); }));
    const held = health(first);
    await pending;
    expect(await (await health(second)).json()).toEqual({ state: 'healthy' });
    second.setHealthResponse(() => Response.json({ state: 'second' }));
    release(Response.json({ error: 'FIRST_ONLY' }, { status: 500 }));
    expect((await held).status).toBe(500);
    expect(await (await health(second)).json()).toEqual({ state: 'second' });
    first.server.stop(true);
    expect(await (await health(second)).json()).toEqual({ state: 'second' });
  } finally {
    first.server.stop(true);
    second.server.stop(true);
  }
});
