import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, mkdir, readdir, readFile, rm, rename, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { NativeDownloads, createDownloadScratch } from '../download_streams.mjs';
import { readlinkSync } from 'node:fs';

const guid = id => `00000000-0000-0000-0000-${id.toString(16).padStart(12, '0')}`;
const begin = id => ({ guid: guid(id), frameId: 'native-frame', suggestedFilename: '../original.txt' });
const progress = (id, state = 'completed', receivedBytes = 0) => ({ guid: guid(id), state,
  receivedBytes, totalBytes: receivedBytes });

// Unit fixtures exercise real stage descriptors and policy bookkeeping. They
// neither mount nor claim native/kernellimits; native tests exercise that seam.
async function fixture(limits = {}) {
  const root = await mkdtemp(join(tmpdir(), 'native-guid-unit-'));
  const directory = join(root, 'published');
  const nativeDirectory = join(root, 'native');
  await mkdir(directory, { mode: 0o700 });
  await mkdir(nativeDirectory, { mode: 0o700 });
  const calls = [];
  let retired = false;
  const owner = await NativeDownloads.open({ directory, nativeDirectory, limits,
    session: { async send(method, params) { calls.push({ method, ...params }); return {}; } },
    admitFrame: frameId => frameId === 'native-frame', retire: () => { retired = true; } });
  const settle = async () => { await Promise.allSettled([...owner.tasks]); };
  return { owner, calls, directory, nativeDirectory, settle, get retired() { return retired; },
    async publish(id, content = '') {
      owner.begin(begin(id));
      await writeFile(join(nativeDirectory, guid(id)), content);
      owner.progress(progress(id, 'completed', Buffer.byteLength(content)));
      await settle();
      return owner.take();
    },
    async cleanup() {
      for (const state of owner.native.values()) clearTimeout(state.timer);
      await settle();
      try { await owner.close(); } catch { await owner.fd.close().catch(() => {}); }
      await rm(root, { recursive: true, force: true });
    } };
}

test('a native GUID owns bounded original bytes and exact acknowledgement', async () => {
  const f = await fixture();
  try {
    const [item] = await f.publish(1, 'original POST/blob bytes');
    assert.equal(await readFile(item.path, 'utf8'), 'original POST/blob bytes');
    assert.equal(item.name, '.._original.txt');
    assert.equal(item.bytes, 24);
    assert.deepEqual(f.calls, [], 'no saveAs, HTTP retry or response buffering');
    assert.deepEqual(await readdir(f.nativeDirectory), []);
    await assert.rejects(f.owner.acknowledge(join(f.directory, guid(9))));
    await f.owner.acknowledge(item.path);
    assert.equal(f.owner.bytes, 0);
    assert.deepEqual(await readdir(f.directory), []);
  } finally { await f.cleanup(); }
});

test('DOM hints and same-URL fetches have no publication entry point', async () => {
  const f = await fixture();
  try {
    assert.equal(f.owner.admitRequest, undefined);
    assert.equal(f.owner.response, undefined);
    assert.deepEqual(f.owner.take(), []);
    f.owner.begin({ ...begin(1), frameId: 'other-frame' });
    await f.settle();
    assert.deepEqual(f.calls, [{ method: 'Browser.cancelDownload', guid: guid(1) }]);
    f.owner.progress(progress(1, 'canceled'));
    await f.settle();
    assert.deepEqual(f.owner.take(), []);
    assert.equal(f.retired, true, 'terminal cancel requires actual native writer retirement');
  } finally { await f.cleanup(); }
});

test('32 retained zero-byte publications reject the 33rd without dropping owners', async () => {
  const f = await fixture();
  try {
    const items = [];
    for (let id = 0; id < 32; id++) items.push(...await f.publish(id));
    assert.equal((await readdir(f.directory)).length, 32);
    f.owner.begin(begin(32));
    await f.settle();
    assert.deepEqual(f.calls, [{ method: 'Browser.cancelDownload', guid: guid(32) }]);
    f.owner.progress(progress(32, 'canceled'));
    await f.settle();
    for (const item of items) await f.owner.acknowledge(item.path);
    assert.deepEqual(await readdir(f.directory), []);
  } finally { await f.cleanup(); }
});

test('only two admitted native transfers/copies and no unbounded rejected owners', async () => {
  const f = await fixture();
  try {
    for (let id = 0; id < 3; id++) f.owner.begin(begin(id));
    await f.settle();
    assert.equal([...f.owner.native.values()].filter(state => state.admitted).length, 2);
    assert.deepEqual(f.calls, [{ method: 'Browser.cancelDownload', guid: guid(2) }]);
    for (let id = 0; id < 3; id++) f.owner.progress(progress(id, 'canceled'));
    await f.settle();
    assert.equal(f.retired, true);
    assert.equal(f.owner.native.size, 3, 'cancel receipts do not discard unsettled native owners');
  } finally { await f.cleanup(); }
});

test('declared and actual oversized bytes cancel and never publish a native file', async () => {
  const f = await fixture({ fileBytes: 4 });
  try {
    assert.deepEqual(await f.publish(1, '12345'), []);
    assert.deepEqual(await readdir(f.directory), []);
    assert.deepEqual(await readdir(f.nativeDirectory), []);
    assert.equal(f.owner.bytes, 0);
    assert.deepEqual(f.calls, [{ method: 'Browser.cancelDownload', guid: guid(1) }]);
  } finally { await f.cleanup(); }
});

test('aggregate publication budget cannot be borrowed by the second copy', async () => {
  const f = await fixture({ sessionBytes: 5 });
  try {
    const [first] = await f.publish(1, '1234');
    assert.deepEqual(await f.publish(2, '23'), []);
    assert.equal(f.owner.bytes, 4);
    assert.equal((await readdir(f.directory)).length, 1);
    await f.owner.acknowledge(first.path);
    assert.equal((await f.publish(3, '23')).length, 1);
  } finally { await f.cleanup(); }
});

test('GUID cancellation alone cannot settle a held native writer; deadline retires kernel owner', async () => {
  const f = await fixture({ deadlineMs: 20 });
  try {
    f.owner.begin(begin(1));
    f.owner.progress({ ...progress(1, 'inProgress'), totalBytes: 51 * 1024 * 1024 });
    await f.settle();
    await assert.rejects(f.owner.close());
    assert.equal(f.owner.native.size, 1);
    assert.equal(f.retired, false);
    await new Promise(resolve => setTimeout(resolve, 40));
    assert.equal(f.retired, true);
    assert.deepEqual(f.owner.take(), []);
  } finally { await f.cleanup(); }
});

test('replaced staged inode preserves cleanup debt and cannot acknowledge another file', async () => {
  const f = await fixture();
  try {
    const [item] = await f.publish(1, 'owned');
    await rename(item.path, `${item.path}-moved`);
    await writeFile(item.path, 'replacement');
    await assert.rejects(f.owner.acknowledge(item.path));
    assert.equal(await readFile(item.path, 'utf8'), 'replacement');
    assert.equal(f.owner.files.size, 1);
    assert.equal(f.owner.bytes, 5);
  } finally { await f.cleanup(); }
});

test('invalid native GUID or duplicate receipt retires instead of aliasing another owner', async () => {
  const f = await fixture();
  try {
    f.owner.begin(begin(1));
    f.owner.begin(begin(1));
    assert.equal(f.retired, true);
    assert.equal(f.owner.native.size, 1);
  } finally { await f.cleanup(); }
});

test('scratch refuses the parent mount namespace before any mount operation', async () => {
  await assert.rejects(createDownloadScratch(readlinkSync('/proc/self/ns/mnt')),
    error => error.reason === 'download_mount_namespace_required');
});
