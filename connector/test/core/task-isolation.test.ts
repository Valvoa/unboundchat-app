// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { harness } from './helpers';

test('repeated fixture names own separate listeners, SQLite files and cleanup', async () => {
  const first = await harness('same-task');
  const second = await harness('same-task');
  try {
    expect(first.dir).not.toBe(second.dir);
    expect(first.running.listenUrl).not.toBe(second.running.listenUrl);
    expect(new URL(first.running.listenUrl).port).not.toBe('0');
    expect(new URL(second.running.listenUrl).port).not.toBe('0');
    expect(first.credentials.gatewayId).not.toBe(second.credentials.gatewayId);
    const token = readFileSync(join(second.dir, 'dev-transport.token'), 'utf8');
    await first.cleanup();
    expect(existsSync(first.dir)).toBe(false);
    expect(existsSync(second.dir)).toBe(true);
    expect(readFileSync(join(second.dir, 'dev-transport.token'), 'utf8')).toBe(token);
    await second.register();
    expect((await second.root()).channelId).toBeDefined();
  } finally {
    await first.cleanup();
    await second.cleanup();
  }
});
