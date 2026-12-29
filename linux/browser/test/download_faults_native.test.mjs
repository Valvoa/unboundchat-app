import test from 'node:test';
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { readFileSync } from 'node:fs';
import { open, readFile, readdir, statfs } from 'node:fs/promises';
import { DriverClient, browserIsAvailable, NATIVE_TEST_TIMEOUT_MS } from './support.mjs';
import { DOWNLOAD_POLICY } from '../download_streams.mjs';

const executable = process.env.UNBOUND_TEST_CHROMIUM;
const enabled = executable ? await browserIsAvailable(executable) : false;
if (executable) assert.ok(enabled, 'requested Chromium must exist');
const options = { skip: !enabled && 'explicit pinned Chromium required', timeout: NATIVE_TEST_TIMEOUT_MS };
const delay = ms => new Promise(resolve => setTimeout(resolve, ms));

async function fixture(t) {
  let started = false;
  let closed = false;
  let sent = 0;
  let pump = Promise.resolve();
  const server = createServer((request, response) => {
    if (request.url !== '/download') {
      response.writeHead(200, { 'Content-Type': 'text/html' });
      response.end('<!doctype html><p>Actual native download fault fixture</p>');
      return;
    }
    started = true;
    response.on('close', () => { closed = true; });
    response.writeHead(200, { 'Content-Type': 'application/octet-stream',
      'Content-Disposition': 'attachment; filename="original.bin"' });
    pump = (async () => {
      const chunk = Buffer.alloc(64 * 1024, 1);
      while (!response.destroyed) {
        sent += chunk.length;
        if (!response.write(chunk)) await new Promise(resolve => {
          const done = () => {
            response.off('drain', done);
            response.off('close', done);
            resolve();
          };
          response.once('drain', done);
          response.once('close', done);
        });
        await delay(10);
      }
    })().catch(() => response.destroy());
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const client = new DriverClient({ authorize: () => ({ allow: true }) });
  t.after(async () => {
    if (client.child.exitCode === null && client.child.signalCode === null) client.child.kill('SIGKILL');
    await client.exit;
    server.closeAllConnections();
    await new Promise(resolve => server.close(resolve));
    await pump;
  });
  await client.start({ executable });
  const base = `http://127.0.0.1:${server.address().port}`;
  await client.command('navigate', { url: base });
  const scratch = `/proc/${client.child.pid}/root/tmp`;
  const fs = await statfs(scratch, { bigint: true });
  assert.equal(fs.type, 0x01021994n);
  assert.ok(fs.bsize * fs.blocks <= BigInt(DOWNLOAD_POLICY.scratchBytes));
  assert.equal((await readFile(`${client.nativeOwner.cgroup}/memory.max`, 'utf8')).trim(), '2147483648');
  assert.equal((await readFile(`${client.nativeOwner.cgroup}/memory.swap.max`, 'utf8')).trim(), '0');
  return { client, scratch, base,
    get started() { return started; }, get closed() { return closed; },
    get sent() { return sent; } };
}

async function waitUntil(predicate) {
  const deadline = Date.now() + 5000;
  while (!predicate() && Date.now() < deadline) await delay(10);
  assert.ok(predicate(), 'actual native upstream lifecycle reached its expected state');
}

test('real ENOSPC on the unchanged private tmpfs retires the native writer without publication', options, async t => {
  const f = await fixture(t);
  await f.client.command('user_navigate', { url: `${f.base}/download` });
  await waitUntil(() => f.started && f.sent > 128 * 1024);
  const roots = (await readdir(f.scratch)).filter(name => name.startsWith('unbound-browser-'));
  assert.equal(roots.length, 1);
  const nativeDirectory = `${f.scratch}/${roots[0]}/downloads`;
  const deadline = Date.now() + 5000;
  let originalNativeFile;
  while (!originalNativeFile && Date.now() < deadline) {
    originalNativeFile = (await readdir(nativeDirectory)).find(name =>
      /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}\.crdownload$/.test(name));
    if (!originalNativeFile) await delay(10);
  }
  assert.ok(originalNativeFile, 'actual original Chromium file writer exists before ENOSPC');
  // Hold the actual writer still until the fullness receipt is captured. If it
  // reacts to ENOSPC first, unlinking its partial file frees pages before statfs.
  // The same native graph resumes against the same full mount below.
  // Allocate actual pages in this helper's original private mount. An injected
  // exception, a sparse truncate or a resized mount would not prove ENOSPC.
  let filler;
  let bytes = 0;
  let failure;
  let full;
  try {
    f.client.nativeOwner.control('cgroup.freeze', '1');
    await waitUntil(() => /^frozen 1$/m.test(readFileSync(
      `/proc/self/fd/${f.client.nativeOwner.cgroupFd}/cgroup.events`, 'utf8')));
    filler = await open(`${f.scratch}/owned-enospc-filler`, 'wx', 0o600);
    const block = Buffer.alloc(1024 * 1024, 1);
    while (bytes <= DOWNLOAD_POLICY.scratchBytes) {
      try {
        const written = await filler.write(block, 0, block.length);
        assert.ok(written.bytesWritten > 0);
        bytes += written.bytesWritten;
      } catch (error) {
        failure = error;
        break;
      }
    }
    full = await statfs(`/proc/self/fd/${filler.fd}`, { bigint: true });
  } finally {
    // The test must not itself keep the retired mount alive through a file FD.
    try {
      await filler?.close();
    } finally {
      f.client.nativeOwner.control('cgroup.freeze', '0');
    }
  }
  assert.equal(failure?.code, 'ENOSPC');
  assert.equal(full.bavail, 0n);
  assert.ok(bytes > 0 && bytes <= DOWNLOAD_POLICY.scratchBytes);
  const outcome = await f.client.exit;
  // A deadline kill also retires the graph, but does not prove ENOSPC caused
  // prompt retirement. Join stderr before checking the actual terminal reason.
  await new Promise(resolve => f.client.child.stderr.closed
    ? resolve() : f.client.child.stderr.once('close', resolve));
  assert.match(f.client.stderr, /^browser_download_native_cancelled$/m);
  assert.doesNotMatch(f.client.stderr, /^browser_download_deadline$/m);
  await waitUntil(() => f.closed);
  assert.equal(outcome.signal, 'SIGKILL');
  assert.equal(f.client.nativeOwner.cleaned, true);
  assert.equal(f.client.messages.filter(message => message.id &&
    message.result?.some?.(item => item.path)).length, 0);
  assert.ok(f.sent > 0, 'original native upstream transfer actually started');
  console.log(JSON.stringify({ event: 'native_download_real_enospc_retired',
    realError: failure.code, allocatedBytes: bytes,
    scratchHardBytes: DOWNLOAD_POLICY.scratchBytes,
    exactCgroupRetired: true, exactStageRetired: true }));
});

test('actual Stop during native acquisition joins the original writer before stage cleanup', options, async t => {
  const f = await fixture(t);
  await f.client.command('user_navigate', { url: `${f.base}/download` });
  await waitUntil(() => f.started && f.sent > 128 * 1024);
  assert.deepEqual((await f.client.command('take_downloads')).result, []);
  assert.deepEqual(await readdir(f.client.nativeOwner.stage), []);
  // This is the shipped command dispatcher, not a fixture-issued helper kill.
  const close = f.client.command('close').catch(error => error);
  const outcome = await f.client.exit;
  const response = await close;
  await waitUntil(() => f.closed);
  assert.equal(f.client.nativeOwner.cleaned, true);
  assert.ok(outcome.signal === 'SIGKILL' ||
    (outcome.code === 0 && response.result?.closed === true),
  'Stop succeeds only through physical native retirement or its joined clean close');
  console.log(JSON.stringify({ event: 'native_download_stop_retired',
    exactCgroupRetired: true, exactStageRetired: true,
    actualExitCode: outcome.code, actualSignal: outcome.signal }));
});
