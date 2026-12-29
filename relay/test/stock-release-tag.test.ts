// SPDX-License-Identifier: MIT
import { execFileSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, readdirSync, rmSync, symlinkSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { expect, it } from 'vitest';

it('uses upstream stable ordering across historical calendar tags and semantic tags', () => {
  const refs = [
    `${'0'.repeat(40)}\trefs/tags/v2026.9.24`,
    `${'a'.repeat(40)}\trefs/tags/v2026.8.31`,
    `${'b'.repeat(40)}\trefs/tags/v2026.10.2`,
    `${'c'.repeat(40)}\trefs/tags/v2026.10.2^{}`,
    `${'d'.repeat(40)}\trefs/tags/v2026.9.30`,
    `${'e'.repeat(40)}\trefs/tags/v2027.1.0-rc1`,
    `${'f'.repeat(40)}\trefs/tags/not-a-release`,
    `${'1'.repeat(40)}\trefs/tags/v0.22.2`,
    `${'2'.repeat(40)}\trefs/tags/v0.22.5`,
    `${'3'.repeat(40)}\trefs/tags/v0.22.5^{}`,
    `${'4'.repeat(40)}\trefs/tags/v0.22.10`,
    `${'5'.repeat(40)}\trefs/tags/v0.22.10^{}`,
    `${'6'.repeat(40)}\trefs/tags/v1.0.0-rc.1`,
    `${'7'.repeat(40)}\trefs/tags/v1.0.0+canary.20261112T033000Z`,
    `${'8'.repeat(40)}\trefs/tags/v01.0.0`,
    `${'9'.repeat(40)}\trefs/tags/v1.00.0`,
    `${'a'.repeat(40)}\trefs/tags/v1.0.00`,
    'garbage',
  ].join('\n');
  for (const input of [refs, refs.split('\n').reverse().join('\n')]) {
    expect(execFileSync('python3', ['test/stock-release-tag.py'], { input, encoding: 'utf8' }).trim())
      .toBe(`v0.22.10 ${'5'.repeat(40)}`);
  }
});

it('keeps future semantic majors within upstream stable tag grammar', () => {
  const refs = ['v0.99.99', 'v1.0.0', 'v999.0.0', 'v1000.0.0']
    .map(tag => `${'a'.repeat(40)}\trefs/tags/${tag}`).join('\n');
  expect(execFileSync('python3', ['test/stock-release-tag.py'], { input: refs, encoding: 'utf8' }).trim())
    .toBe(`v999.0.0 ${'a'.repeat(40)}`);
});

it('fails clearly when no upstream stable release can be selected', () => {
  for (const input of ['', `${'a'.repeat(40)}\trefs/tags/v2026.9.24`,
    `${'a'.repeat(40)}\trefs/tags/v0.23.0-rc1`, `${'a'.repeat(40)}\trefs/tags/v0.22.5^{}`, 'garbage']) {
    expect(() => execFileSync('python3', ['test/stock-release-tag.py'], { input, stdio: ['pipe', 'pipe', 'pipe'] }))
      .toThrow('cannot determine newest stock Hermes release: no upstream stable release tags');
  }
});

it('refuses conflicting refs rather than choosing a commit by lexical order', () => {
  for (const suffix of ['', '^{}']) {
    const refs = [`${'a'.repeat(40)}\trefs/tags/v0.22.5`,
      `${'b'.repeat(40)}\trefs/tags/v0.22.5${suffix}`,
      `${'c'.repeat(40)}\trefs/tags/v0.22.5${suffix}`].join('\n');
    expect(() => execFileSync('python3', ['test/stock-release-tag.py'], { input: refs, stdio: ['pipe', 'pipe', 'pipe'] }))
      .toThrow('cannot determine newest stock Hermes release: conflicting tag refs');
  }
});

it('accepts lightweight tags and identical refs but refuses an orphaned peeled ref', () => {
  const ref = `${'a'.repeat(40)}\trefs/tags/v0.22.5`;
  expect(execFileSync('python3', ['test/stock-release-tag.py'], { input: `${ref}\n${ref}`, encoding: 'utf8' }).trim())
    .toBe(`v0.22.5 ${'a'.repeat(40)}`);
  expect(() => execFileSync('python3', ['test/stock-release-tag.py'], {
    input: `${ref}\n${'b'.repeat(40)}\trefs/tags/v0.22.6^{}`, stdio: ['pipe', 'pipe', 'pipe'],
  })).toThrow('cannot determine newest stock Hermes release: peeled tag has no base ref');
});

it('stops latest mode before cache mutation when release selection is undecidable', () => {
  expect(() => execFileSync('bash', ['-c', `
source test/run-stock-hermes.sh
git() { printf '%s\\n' 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa refs/tags/v2026.9.24'; }
stock_prune_latest_cache() { echo forbidden_cache_prune >&2; return 97; }
stock_prepare_cache() { echo forbidden_cache_prepare >&2; return 97; }
stock_main --latest-release
`], { env: { PATH: process.env.PATH, TMPDIR: process.env.TMPDIR } as unknown as NodeJS.ProcessEnv, stdio: ['pipe', 'pipe', 'pipe'] }))
    .toThrow('cannot determine newest stock Hermes release: no upstream stable release tags');
});

it('keeps only the selected release checkout without touching unrelated data or symlinks', () => {
  const root = mkdtempSync(join(tmpdir(), 'stock-latest-cache.'));
  try {
    for (const name of ['v2026.8.31', 'v2026.9.1', 'v2026.10.2', 'source', 'pinned']) {
      mkdirSync(join(root, name));
    }
    symlinkSync(join(root, 'pinned'), join(root, 'v2026.7.1'));
    execFileSync('bash', ['-c', 'source test/run-stock-hermes.sh; stock_prune_latest_cache "$1" "$2"',
      'stock-cache-test', root, 'v2026.10.2']);
    expect(readdirSync(root).sort()).toEqual(['pinned', 'source', 'v2026.10.2', 'v2026.7.1']);
  } finally {
    rmSync(root, { recursive: true });
  }
});

it('accepts the nightly argument but refuses latest-release network access in local-only mode', () => {
  expect(() => execFileSync('bash', ['test/run-stock-hermes.sh', '--latest-release'], {
    env: { ...process.env, HERMES_STOCK_LOCAL_ONLY: '1' }, stdio: ['pipe', 'pipe', 'pipe'],
  })).toThrow('Stock latest verification needs network access; local-only mode refuses it.');
});
