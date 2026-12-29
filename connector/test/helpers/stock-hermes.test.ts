// SPDX-License-Identifier: MIT
import { afterEach, expect, test } from 'bun:test';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { allowMissingHermesFixtures, stockHermesFixtures } from './stock-hermes';

const roots: string[] = [];
afterEach(() => { for (const root of roots.splice(0)) rmSync(root, { recursive: true, force: true }); });

test('stock fixtures require explicit absolute executable and source paths', () => {
  const root = mkdtempSync(join(import.meta.dir, '.stock-fixture-')); roots.push(root);
  mkdirSync(join(root, 'hermes_cli'));
  writeFileSync(join(root, 'hermes_cli/auth.py'), '');
  const python = join(root, 'python'); writeFileSync(python, '#!/bin/sh\n', { mode: 0o700 });
  const valid = { UNBOUND_TEST_HERMES_PYTHON: python, UNBOUND_TEST_HERMES_UPSTREAM: root };
  expect(stockHermesFixtures(valid)).toEqual({ python, upstream: root });
  for (const env of [{}, { ...valid, UNBOUND_TEST_HERMES_PYTHON: '' }, { ...valid, UNBOUND_TEST_HERMES_UPSTREAM: '' },
    { ...valid, UNBOUND_TEST_HERMES_PYTHON: 'python' }, { ...valid, UNBOUND_TEST_HERMES_UPSTREAM: join(root, 'missing') },
    { ...valid, UNBOUND_TEST_HERMES_PYTHON: join(root, 'hermes_cli/auth.py') }]) {
    expect(() => stockHermesFixtures(env)).toThrow('Stock Hermes fixtures missing or invalid: set UNBOUND_TEST_HERMES_PYTHON');
  }
});

test('fixture opt-out is explicit and unavailable in CI', () => {
  expect(allowMissingHermesFixtures({})).toBe(false);
  expect(allowMissingHermesFixtures({ UNBOUND_ALLOW_MISSING_HERMES_FIXTURES: 'true' })).toBe(false);
  const optOut = { UNBOUND_ALLOW_MISSING_HERMES_FIXTURES: '1' };
  expect(allowMissingHermesFixtures(optOut)).toBe(true);
  for (const ci of [{ CI: '1' }, { CI: 'true' }, { CI: 'TRUE' }, { GITHUB_ACTIONS: 'true' }]) {
    expect(allowMissingHermesFixtures({ ...optOut, ...ci })).toBe(false);
  }
});

test('native fixtures use a separate required runtime and require the native modules', () => {
  const root = mkdtempSync(join(import.meta.dir, '.stock-native-')); roots.push(root);
  mkdirSync(join(root, 'hermes_cli')); mkdirSync(join(root, 'gateway'));
  writeFileSync(join(root, 'hermes_cli/auth.py'), '');
  const python = join(root, 'python'); writeFileSync(python, '#!/bin/sh\n', { mode: 0o700 });
  const minimum = { UNBOUND_TEST_HERMES_PYTHON: python, UNBOUND_TEST_HERMES_UPSTREAM: root };
  expect(() => stockHermesFixtures(minimum, true)).toThrow('UNBOUND_TEST_HERMES_NATIVE_PYTHON');
  const native = { ...minimum, UNBOUND_TEST_HERMES_NATIVE_PYTHON: python, UNBOUND_TEST_HERMES_NATIVE_UPSTREAM: root };
  expect(() => stockHermesFixtures(native, true)).toThrow('UNBOUND_TEST_HERMES_NATIVE_UPSTREAM');
  for (const module of ['session_controls', 'run_runtime', 'run_bootstrap', 'runtime_ownership', 'run_api']) writeFileSync(join(root, 'gateway', module + '.py'), '');
  expect(stockHermesFixtures(native, true)).toEqual({ python, upstream: root });
  for (const field of ['UNBOUND_TEST_HERMES_NATIVE_PYTHON', 'UNBOUND_TEST_HERMES_NATIVE_UPSTREAM']) {
    expect(() => stockHermesFixtures({ ...native, [field]: '' }, true)).toThrow('Stock Hermes fixtures missing or invalid');
  }
});
