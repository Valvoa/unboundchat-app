// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { mkdtempSync, renameSync, rmSync, writeFileSync, readFileSync, existsSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileCondition } from './file-condition';

test('file condition accepts existing state and observes atomic replacement', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'file-condition-'));
  const state = join(dir, 'state');
  try {
    writeFileSync(state, 'old');
    await fileCondition(dir, () => existsSync(state));
    const changed = fileCondition(dir, () => readFileSync(state, 'utf8') === 'new');
    writeFileSync(join(dir, 'pending'), 'new');
    renameSync(join(dir, 'pending'), state);
    await changed;
    expect(readFileSync(state, 'utf8')).toBe('new');
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('file condition propagates predicate failures and releases its watcher', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'file-condition-'));
  try {
    await expect(fileCondition(dir, () => { throw Error('fixture_broken'); })).rejects.toThrow('fixture_broken');
  } finally { rmSync(dir, { recursive: true, force: true }); }
});
