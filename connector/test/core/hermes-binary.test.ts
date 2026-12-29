// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { chmodSync, mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

// Dynamic import keeps the missing resolver itself a visible red test.
test('Hermes discovery falls back to the official user install and rejects writable candidates', async () => {
  const { resolveHermesBinary } = await import('../../src/core/hermes-binary');
  const root = mkdtempSync(join(import.meta.dir, '.hermes-path-'));
  try {
    const bin = join(root, '.local/bin'), path = join(root, 'service-bin');
    mkdirSync(bin, { recursive: true }); mkdirSync(path);
    const binary = join(bin, 'hermes');
    writeFileSync(binary, '#!/bin/sh\nexit 0\n', { mode: 0o755 });
    const log: string[] = [], options = { env: { HOME: root, PATH: path }, systemPath: join(root, 'system-hermes'), log: (code: string) => log.push(code) };
    expect(resolveHermesBinary(options)).toBe(binary);
    const first = join(path, 'hermes');
    writeFileSync(first, '#!/bin/sh\nexit 0\n', { mode: 0o755 });
    expect(resolveHermesBinary(options)).toBe(first);
    chmodSync(first, 0o777);
    expect(resolveHermesBinary(options)).toBe(binary);
    expect(log).toContain('hermes_binary_rejected_writable');
    chmodSync(binary, 0o777);
    expect(resolveHermesBinary(options)).toBeNull();
    chmodSync(binary, 0o644);
    expect(resolveHermesBinary(options)).toBeNull();
    expect(log).toContain('hermes_binary_rejected_not_executable');
    chmodSync(binary, 0o755);
    rmSync(first); symlinkSync(binary, first);
    expect(resolveHermesBinary(options)).toBe(binary);
    expect(resolveHermesBinary({ ...options, uid: 2147483647 })).toBe(process.getuid?.() === 0 ? binary : null);
    if (process.getuid?.() !== 0) expect(log).toContain('hermes_binary_rejected_owner');
    rmSync(first); mkdirSync(first);
    expect(resolveHermesBinary(options)).toBe(binary);
    expect(log).toContain('hermes_binary_rejected_not_file');
    rmSync(first, { recursive: true }); symlinkSync(first, first);
    expect(resolveHermesBinary(options)).toBe(binary);
    expect(log).toContain('hermes_binary_inspection_failed');
    chmodSync(binary, 0o775);
    expect(resolveHermesBinary(options)).toBeNull();
    expect(log.join()).not.toContain(root);
  } finally { rmSync(root, { recursive: true, force: true }); }
});
