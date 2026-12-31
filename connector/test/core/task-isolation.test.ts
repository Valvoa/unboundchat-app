// SPDX-License-Identifier: MIT
import { assertReleased, rebind } from "../support/ports";
import { Database } from "bun:sqlite";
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

test('restart leaves an occupied saved phone port alone', async () => {
  const h = await harness('restart-port');
  const blocker = Bun.serve({ hostname: '127.0.0.1', port: 0, fetch: () => new Response('occupied') });
  try {
    await h.running.stop();
    const db = new Database(join(h.dir, 'delivery.sqlite'));
    try { db.query('UPDATE phone_mcp_config SET port=?').run(blocker.port!); }
    finally { db.close(); }
    await h.restart();
    const url = h.running.status().bindings[0]!.mcpUrl!;
    expect(new URL(url).port).not.toBe(String(blocker.port));
    expect(await (await fetch(blocker.url)).text()).toBe('occupied');
    await h.register();
    expect((await h.root()).channelId).toBeDefined();
  } finally {
    await blocker.stop(true);
    await h.cleanup();
  }
});

test('fixed-address restart retries only occupied listeners and stops after five attempts', async () => {
  const busy = Object.assign(new Error('busy'), { code: 'EADDRINUSE' });
  let attempts = 0;
  expect(await rebind(() => {
    if (++attempts < 3) throw busy;
    return 'ready';
  })).toBe('ready');
  attempts = 0;
  await expect(rebind(async () => { attempts++; throw busy; })).rejects.toBe(busy);
  expect(attempts).toBe(5);
  attempts = 0;
  const denied = Object.assign(new Error('denied'), { code: 'EACCES' });
  await expect(rebind(() => { attempts++; throw denied; })).rejects.toBe(denied);
  expect(attempts).toBe(1);
});

test('an unfinished stop is detected before restarting a listener', async () => {
  const late = Bun.serve({ hostname: '127.0.0.1', port: 0, fetch: () => new Response() });
  const url = late.url.href;
  try {
    expect(() => assertReleased([url])).toThrow('connector_listener_still_open');
  } finally { await late.stop(true); }
  assertReleased([url]);
});
