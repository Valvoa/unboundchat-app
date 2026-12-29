import test from 'node:test';
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { readFile, readdir, statfs } from 'node:fs/promises';
import { createGzip } from 'node:zlib';
import { DriverClient, browserIsAvailable, NATIVE_TEST_TIMEOUT_MS } from './support.mjs';
import { DOWNLOAD_POLICY } from '../download_streams.mjs';

const executable = process.env.UNBOUND_TEST_CHROMIUM;
const enabled = executable ? await browserIsAvailable(executable) : false;
if (executable) assert.ok(enabled, 'requested Chromium must exist');
const options = { skip: !enabled && 'explicit pinned Chromium required', timeout: NATIVE_TEST_TIMEOUT_MS };
const delay = ms => new Promise(resolve => setTimeout(resolve, ms));

async function fixture(t, respond) {
  const hits = [];
  const server = createServer((req, res) => {
    hits.push({ path: req.url, method: req.method, cookie: req.headers.cookie });
    Promise.resolve(respond(req, res)).catch(() => res.destroy());
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const client = new DriverClient({ authorize: () => ({ allow: true }) });
  t.after(async () => {
    if (client.child.exitCode === null) client.child.kill('SIGKILL');
    await client.exit; // fixture joins exact UUID kernel emptiness and stage FD cleanup
    server.closeAllConnections();
    await new Promise(resolve => server.close(resolve));
  });
  await client.start({ executable });
  assert.equal((await readFile(`${client.nativeOwner.cgroup}/memory.max`, 'utf8')).trim(), '2147483648');
  assert.equal((await readFile(`${client.nativeOwner.cgroup}/memory.swap.max`, 'utf8')).trim(), '0');
  const scratch = `/proc/${client.child.pid}/root/tmp`;
  const fs = await statfs(scratch, { bigint: true });
  assert.equal(fs.type, 0x01021994n);
  assert.ok(fs.bsize * fs.blocks <= BigInt(DOWNLOAD_POLICY.scratchBytes));
  assert.ok(fs.files <= BigInt(DOWNLOAD_POLICY.scratchInodes));
  let peakScratch = 0n;
  const monitor = setInterval(() => {
    statfs(scratch, { bigint: true }).then(value => {
      const used = (value.blocks - value.bfree) * value.bsize;
      if (used > peakScratch) peakScratch = used;
    }, () => {}); // exact child exit ends the inaccessible private mount
  }, 10);
  t.after(() => clearInterval(monitor));
  const base = `http://127.0.0.1:${server.address().port}`;
  const take = async (wait = 5000) => {
    const end = Date.now() + wait;
    while (Date.now() < end) {
      const response = await client.command('take_downloads');
      assert.equal(response.error, undefined);
      if (response.result.length) return response.result;
      await delay(20);
    }
    return [];
  };
  const click = async path => {
    await client.command('navigate', { url: `${base}${path}` });
    await client.command('takeover_start');
    return client.command('user_click', { x: 50, y: 50 });
  };
  return { client, base, hits, take, click, scratch,
    get peakScratch() { return peakScratch; },
    async receipt() {
      assert.ok(peakScratch <= BigInt(DOWNLOAD_POLICY.scratchBytes));
      const peak = Number((await readFile(`${client.nativeOwner.cgroup}/memory.peak`, 'utf8')).trim());
      assert.ok(peak <= 2147483648);
      console.log(JSON.stringify({ event: 'native_download_kernel_budget',
        scratchPeakBytes: String(peakScratch), scratchHardBytes: DOWNLOAD_POLICY.scratchBytes,
        memoryPeakBytes: peak, cgroup: client.nativeOwner.cgroup }));
    } };
}

function html(response, script) {
  response.writeHead(200, { 'Content-Type': 'text/html' });
  response.end(`<!doctype html><button style="position:absolute;left:10px;top:10px;width:120px;height:80px" onclick="${script}">Download</button>`);
}

async function emitLarge(response, { gzip = false, endless = false } = {}) {
  response.writeHead(200, { 'Content-Type': 'application/octet-stream',
    'Content-Disposition': 'attachment; filename="large.bin"',
    ...(gzip ? { 'Content-Encoding': 'gzip' } : {}) });
  const output = gzip ? createGzip() : response;
  if (gzip) { output.on('error', () => {}); output.pipe(response); response.on('close', () => output.destroy()); }
  const chunk = Buffer.alloc(64 * 1024, 1);
  for (let count = 0; !response.destroyed && (endless || count < 1024); count++) {
    if (!output.write(chunk)) await new Promise(resolve => {
      const done = () => { output.off('drain', done); response.off('close', done); resolve(); };
      output.once('drain', done); response.once('close', done);
    });
    if (endless) await delay(100);
  }
  if (!response.destroyed) output.end();
}

test('shipped driver preserves original authenticated redirect and POST response; no retry', options, async t => {
  let body;
  const f = await fixture(t, async (req, res) => {
    if (req.url === '/post') {
      const chunks = [];
      for await (const chunk of req) chunks.push(chunk);
      body = Buffer.concat(chunks).toString();
      res.writeHead(200, { 'Content-Type': 'text/plain', 'Content-Disposition': 'attachment; filename="post.txt"' });
      res.end('original POST bytes');
    } else if (req.url === '/redirect') { res.writeHead(302, { Location: '/authenticated' }); res.end(); }
    else if (req.url === '/authenticated') {
      assert.match(req.headers.cookie ?? '', /download_session=owned/);
      res.writeHead(200, { 'Content-Type': 'text/plain', 'Content-Disposition': 'attachment; filename="cookie.txt"' });
      res.end('original authenticated bytes');
    } else {
      res.writeHead(200, { 'Content-Type': 'text/html', 'Set-Cookie': 'download_session=owned; Path=/' });
      res.end('<form action="/post" method="post"><input name="value" value="original"><button style="position:absolute;left:10px;top:10px;width:120px;height:80px">Send</button></form>');
    }
  });
  await f.client.command('navigate', { url: f.base });
  await f.client.command('user_navigate', { url: `${f.base}/redirect` });
  const [cookie] = await f.take();
  assert.ok(cookie);
  assert.equal(await readFile(cookie.path, 'utf8'), 'original authenticated bytes');
  await f.client.command('ack_download', { path: cookie.path });
  await f.click('/form');
  const [post] = await f.take();
  assert.ok(post);
  assert.equal(await readFile(post.path, 'utf8'), 'original POST bytes');
  assert.equal(body, 'value=original');
  assert.equal(f.hits.filter(hit => hit.path === '/post').length, 1);
  assert.equal(f.hits.filter(hit => hit.path === '/post')[0].method, 'POST');
  assert.equal(f.hits.filter(hit => hit.path === '/authenticated').length, 1);
  await f.receipt();
});

test('genuine native attribute and blob GUIDs publish; concurrent same URL fetch does not', options, async t => {
  const f = await fixture(t, (req, res) => {
    if (req.url === '/target') { res.writeHead(200, { 'Content-Type': 'text/plain' }); res.end('original text'); }
    else if (req.url === '/blob') html(res, "let a=document.createElement('a');a.href=window.URL.createObjectURL(new window.Blob(['original blob']));a.download='blob.txt';a.click()");
    else html(res, "fetch('/target');let a=document.createElement('a');a.href='/target';a.download='attribute.txt';a.click()");
  });
  await f.click('/attribute');
  const [attribute] = await f.take();
  assert.ok(attribute);
  assert.equal(attribute.name, 'attribute.txt');
  assert.equal(await readFile(attribute.path, 'utf8'), 'original text');
  assert.equal(f.hits.filter(hit => hit.path === '/target').length, 2);
  assert.deepEqual((await f.client.command('take_downloads')).result, []);
  await f.click('/blob');
  const [blob] = await f.take();
  assert.ok(blob, JSON.stringify({ blocked: f.client.messages.filter(m => m.event === 'navigationBlocked')
    .map(m => ({ reason: m.reason, scheme: m.url?.split(':')[0] })), diagnostic: f.client.stderr,
    console: (await f.client.command('console')).result }));
  assert.equal(await readFile(blob.path, 'utf8'), 'original blob');
  assert.equal(blob.name, 'blob.txt');
  await f.receipt();
});

test('preventDefault fetch and handler removal never publish a same URL page response', options, async t => {
  const f = await fixture(t, (req, res) => {
    if (req.url === '/target') { res.writeHead(200, { 'Content-Type': 'text/plain' }); res.end('ordinary response'); }
    else if (req.url === '/fetch') html(res, "fetch('/target')");
    else {
      res.writeHead(200, { 'Content-Type': 'text/html' });
      res.end('<a href="/target" download="wrong.txt" style="position:absolute;left:10px;top:10px;width:120px;height:80px" onclick="this.removeAttribute(\'download\')">Open</a>');
    }
  });
  await f.click('/fetch');
  await delay(100);
  assert.deepEqual((await f.client.command('take_downloads')).result, []);
  await f.click('/remove');
  assert.deepEqual((await f.client.command('take_downloads')).result, []);
  assert.deepEqual(await readdir(f.client.nativeOwner.stage), []);
  await f.receipt();
});

for (const gzip of [false, true]) {
  test(`actual ${gzip ? 'compressed small wire representation' : 'missing Content-Length'} >50MiB never publishes and has kernel bounded overshoot`, options, async t => {
    let closed = false;
    const f = await fixture(t, (req, res) => {
      res.on('close', () => { closed = true; });
      return emitLarge(res, { gzip });
    });
    await f.client.command('user_navigate', { url: f.base });
    const end = Date.now() + 10000;
    while (!closed && Date.now() < end) await delay(20);
    assert.equal(closed, true, 'actual upstream transfer retired');
    // A canceled native GUID requires exact kernel exit, not a terminal
    // progress message that can precede Chromium's file-thread teardown.
    await delay(200);
    if (f.client.child.exitCode === null && f.client.child.signalCode === null) {
      const items = (await f.client.command('take_downloads')).result;
      assert.deepEqual(items, [], 'oversized original native file never publishes');
      assert.deepEqual(await readdir(f.client.nativeOwner.stage), []);
      const native = await readdir(`${f.scratch}/${(await readdir(f.scratch))
        .find(name => name.startsWith('unbound-browser-'))}/downloads`);
      assert.deepEqual(native, [], 'completed native source was actually removed');
      await f.receipt();
    } else {
      const outcome = await f.client.exit;
      assert.equal(outcome.signal, 'SIGKILL');
      assert.equal(f.client.nativeOwner.cleaned, true);
      console.log(JSON.stringify({ event: 'oversized_native_retired',
        scratchPeakBytes: String(f.peakScratch), scratchHardBytes: DOWNLOAD_POLICY.scratchBytes,
        exactCgroupRetired: true, exactStageRetired: true }));
    }
    assert.ok(f.peakScratch <= BigInt(DOWNLOAD_POLICY.scratchBytes));
  });
}

test('endless native acquisition reaches absolute deadline and exact helper/cgroup/stage retirement',
  { ...options, timeout: 90_000 }, async t => {
    let closed = false;
    const f = await fixture(t, (req, res) => {
      res.on('close', () => { closed = true; });
      return emitLarge(res, { endless: true });
    });
    const start = Date.now();
    await f.client.command('user_navigate', { url: f.base });
    const outcome = await f.client.exit;
    assert.equal(outcome.signal, 'SIGKILL');
    assert.ok(Date.now() - start >= DOWNLOAD_POLICY.deadlineMs);
    assert.ok(Date.now() - start < DOWNLOAD_POLICY.deadlineMs + 10000);
    assert.equal(closed, true);
    assert.equal(f.client.nativeOwner.cleaned, true);
    assert.ok(f.peakScratch <= BigInt(DOWNLOAD_POLICY.scratchBytes));
    console.log(JSON.stringify({ event: 'native_download_deadline_retired', elapsedMs: Date.now() - start,
      scratchPeakBytes: String(f.peakScratch), exactCgroupRetired: true, exactStageRetired: true }));
  });
