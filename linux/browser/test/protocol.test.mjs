import assert from 'node:assert/strict';
import { test } from 'node:test';

import { DriverClient, withDeadline } from './support.mjs';

test('malformed and oversized input get bounded safe errors', { timeout: 15_000 }, async (t) => {
  const client = new DriverClient();
  t.after(() => {
    if (client.child.exitCode === null) client.child.kill('SIGKILL');
  });

  client.writeRaw('{"id":7,not-json}\n');
  const malformed = await client.waitFor((message) => message.id === 7);
  assert.deepEqual(malformed.error, { code: 'browser_invalid_request' });

  const prefix = '{"id":8,"method":"inspect","params":{"padding":"';
  client.writeRaw(`${prefix}${'x'.repeat(300_000)}"}}\n`);
  const oversized = await client.waitFor((message) => message.id === 8);
  assert.deepEqual(oversized.error, { code: 'browser_invalid_request' });

  await client.close();
  for (const line of client.stdout.trim().split('\n')) {
    assert.ok(Buffer.byteLength(line) < 12 * 1024 * 1024);
  }
});

test('errors never copy private input into output or diagnostics', { timeout: 15_000 }, async (t) => {
  const secret = 'PRIVATE_VALUE_DO_NOT_COPY_7849';
  const client = new DriverClient();
  t.after(() => {
    if (client.child.exitCode === null) client.child.kill('SIGKILL');
  });

  const response = await client.command('initialize', {
    browserExecutable: `/missing/${secret}`,
    bridgeName: '__ubcAgent_test',
    bridgeSource: `throw new Error(${JSON.stringify(secret)})`,
    width: 1280,
    height: 2200,
  });
  assert.deepEqual(response.error, { code: 'browser_engine_unavailable' });
  assert.equal(client.stdout.includes(secret), false);
  assert.equal(client.stderr.includes(secret), false);
  // The failed start still names its step, without any of the private input.
  assert.equal(client.stderr, 'browser_engine_launch_failed\n');

  await client.close();
  await withDeadline(client.exit, 5_000);
});
