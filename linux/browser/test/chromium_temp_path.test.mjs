import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdir, rm } from 'node:fs/promises';
import { join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { browserIsAvailable, createBrowserFixtureDirectory, DriverClient, processDescendants,
  waitForProcessesGone, withDeadline } from './support.mjs';

const executable = process.env.UNBOUND_TEST_CHROMIUM;
const available = executable && await browserIsAvailable(executable);
if (executable) assert.ok(available, 'requested test Chromium must exist');
const nativeOptions = { timeout: 60_000, ...(available ? {} : { skip: 'test Chromium is not configured' }) };
const sandbox = fileURLToPath(new URL('../sandbox.mjs', import.meta.url));

async function withLongTemp(action) {
  const owned = await createBrowserFixtureDirectory('ubc-path-test-');
  const long = join(owned, 'x'.repeat(120));
  await mkdir(long, { mode: 0o700 });
  assert.ok(Buffer.byteLength(long) > 108, 'fixture exceeds Linux Unix socket path capacity');
  try {
    await action(long);
  } finally {
    await rm(owned, { recursive: true, force: true });
  }
}

test('code sandbox launches with an inherited long temporary directory', nativeOptions, async () => {
  await withLongTemp(async long => {
    const child = spawn(process.execPath, [sandbox], {
      env: { ...process.env, TMPDIR: long }, stdio: ['pipe', 'pipe', 'pipe'],
    });
    const exited = once(child, 'exit');
    let output = '';
    child.stdout.setEncoding('utf8').on('data', chunk => {
      output += chunk;
      assert.ok(output.length < 16_384, 'fixture reply stays bounded');
    });
    child.stderr.resume();
    child.stdin.end(`${JSON.stringify({ id: 1, code: 'return 37;', inputs: [], chromium: executable })}\n`);
    try {
      const [status] = await withDeadline(exited, 40_000);
      assert.equal(status, 0);
      const reply = JSON.parse(output.trim());
      assert.equal(reply.ok, true);
      assert.equal(reply.result, 37);
    } finally {
      if (child.exitCode === null && child.signalCode === null) {
        child.kill('SIGTERM');
        try { await withDeadline(exited, 5_000); }
        catch { child.kill('SIGKILL'); await withDeadline(exited, 5_000); }
      }
    }
  });
});

for (const persistent of [false, true]) {
  test(`${persistent ? 'persistent' : 'ephemeral'} browser launches with a long temporary directory`, nativeOptions, async () => {
    await withLongTemp(async long => {
      const client = new DriverClient({ environment: { ...process.env, TMPDIR: long } });
      let descendants = [];
      try {
        await client.start({ executable, persistent, ...(persistent ? { profileDir: join(long, 'profile') } : {}) });
        descendants = await processDescendants(client.child.pid);
        assert.ok(descendants.length > 0, 'actual Chromium processes started');
      } finally {
        await client.close();
        await waitForProcessesGone(descendants);
      }
    });
  });
}
