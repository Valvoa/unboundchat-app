import assert from 'node:assert/strict';
import { fileURLToPath } from 'node:url';
import { test } from 'node:test';
import { lstat, realpath, rm } from 'node:fs/promises';
import { dirname } from 'node:path';

import { createBrowserFixtureDirectory, DriverClient, withDeadline } from './support.mjs';

const unreadyHelper = fileURLToPath(new URL('./fixtures/unready_helper.mjs', import.meta.url));

test('a helper that never becomes ready fails with its verdict and stderr', { timeout: 15_000 }, async (t) => {
  const client = new DriverClient({ driver: unreadyHelper });
  t.after(async () => {
    if (client.child.exitCode === null) client.child.kill('SIGKILL');
    await withDeadline(client.exit, 5_000);
  });
  await assert.rejects(
    client.start({ executable: '/snap/bin/chromium' }),
    (error) => {
      assert.match(error.message, /browser_engine_unavailable/);
      assert.match(error.message, /helper stderr: browser_engine_launch_timed_out/);
      return true;
    },
  );
  client.child.stdin.end();
  await withDeadline(client.exit, 5_000);
});

test('a launcher that cannot be spawned fails every wait instead of crashing', { timeout: 15_000 }, async () => {
  const client = new DriverClient({ launcher: '/nonexistent/unbound-test-launcher' });
  await Promise.all([
    assert.rejects(client.command('initialize', {}),
      /helper exited before the expected protocol message \(spawn error: ENOENT\)/),
    assert.rejects(client.waitFor(message => message.event === 'owner_ready'),
      /helper exited before the expected protocol message \(spawn error: ENOENT\)/),
  ]);
  assert.equal(client.spawnError.code, 'ENOENT');
  assert.deepEqual(await withDeadline(client.exit, 5_000), { code: null, signal: null });
  assert.equal(client.nativeOwner.cleaned, true);
});

test('a runtime that the namespace launcher cannot execute fails every wait', { timeout: 15_000 }, async () => {
  const client = new DriverClient({ runtime: '/nonexistent/unbound-test-runtime' });
  const failure = /helper exited before the expected protocol message \(helper stderr: unshare: failed to execute \/nonexistent\/unbound-test-runtime: No such file or directory\)/;
  await Promise.all([
    assert.rejects(client.command('initialize', {}), failure),
    assert.rejects(client.waitFor(message => message.event === 'owner_ready'), failure),
  ]);
  assert.equal(client.spawnError, null);
  assert.deepEqual(await withDeadline(client.exit, 5_000), { code: 127, signal: null });
  assert.equal(client.nativeOwner.cleaned, true);
});

test('native browser fixture locators remain private and visible outside /tmp', async t => {
  const directory = await createBrowserFixtureDirectory('browser-locator-');
  t.after(() => rm(directory, { recursive: true, force: true }));
  assert.equal(dirname(directory), await realpath(dirname(fileURLToPath(import.meta.url))));
  assert.ok(!directory.startsWith('/tmp/'));
  assert.equal((await lstat(directory)).mode & 0o777, 0o700);
  await assert.rejects(createBrowserFixtureDirectory('../escaped-'),
    error => error.code === 'ERR_ASSERTION');
});

test('a met deadline leaves no timer behind', async () => {
  const timers = () => process.getActiveResourcesInfo().filter((kind) => kind === 'Timeout').length;
  const before = timers();
  assert.equal(await withDeadline(Promise.resolve('done'), 60_000), 'done');
  assert.equal(timers(), before);
});
