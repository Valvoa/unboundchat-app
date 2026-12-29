import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { test } from 'node:test';

import { browserIsAvailable, DriverClient, NATIVE_TEST_TIMEOUT_MS } from './support.mjs';
import { startTaskFixtureServer, taskNames } from './task_fixture_server.mjs';

const executable = process.env.UNBOUND_TEST_CHROMIUM || '/snap/bin/chromium';
const native = { timeout: NATIVE_TEST_TIMEOUT_MS * 2 };

async function harness(t, name) {
  // These scenarios are required in CI. Missing Chromium is a failure, not a skip.
  assert.ok(await browserIsAvailable(executable), 'required task Chromium is unavailable');
  const site = await startTaskFixtureServer();
  t.after(site.close);
  const origins = new Set([site.origin, site.foreignOrigin]);
  const client = new DriverClient({ authorize: message => ({ allow: origins.has(new URL(message.url).origin) }) });
  t.after(async () => {
    if (client.child.exitCode === null) await client.close();
    else await client.exit;
  });
  await client.start({ executable, agentName: '__ubcAx_tasks' });
  const url = name.startsWith('/redirect/') ? site.origin + name : site.url(name);
  const opened = await client.command('navigate', { url });
  assert.ok(opened.result, JSON.stringify(opened.error));
  return { client, site };
}
async function snapshot(client, args = {}) {
  const reply = await client.command('axSnapshot', args);
  assert.ok(reply.result, JSON.stringify(reply.error));
  return reply.result;
}
function target(snap, name, role) {
  const nodes = snap.nodes.filter(node => node.name === name && (role ? node.role === role : node.role !== 'generic'));
  assert.equal(nodes.length, 1, `${name} must have one real target`);
  return nodes[0];
}
async function act(client, snap, name, action = 'click', extra = {}, role) {
  const node = target(snap, name, role);
  return client.command('axAct', { doc: snap.doc, ref: node.ref, action, ...extra });
}
async function state(client) {
  // Independent readback through the shipped legacy read bridge. It does not
  // choose targets or execute JS; it checks actual page effects, not receipts.
  const reply = await client.command('inspect', { maxTextChars: 30000, maxElements: 0 });
  assert.ok(reply.result, JSON.stringify(reply.error));
  const observed = typeof reply.result === 'string' ? JSON.parse(reply.result) : reply.result;
  const match = observed.text.match(/\{"clicks":.*?\}/s);
  assert.ok(match, 'fixture state must be readable');
  return JSON.parse(match[0]);
}
function ok(reply) { assert.equal(reply.result?.code, 'OK', JSON.stringify(reply)); }

// Fixture/server tests also run when native input is unavailable.
test('shared fixture server is loopback only, serves 19 pages and real redirects', async t => {
  const site = await startTaskFixtureServer();
  t.after(site.close);
  for (const name of taskNames) {
    const response = await fetch(site.url(name));
    assert.equal(response.status, 200);
    assert.match(await response.text(), /id="task-state"/);
  }
  const response = await fetch(site.origin + '/redirect/one');
  assert.equal(response.url, site.url('redirect-chain'));
  assert.equal(site.count('/redirect/one'), 1);
  assert.equal(site.count('/redirect/two'), 1);
  assert.equal((await fetch(site.origin + '/../../pubspec.yaml')).status, 404);
  assert.equal((await fetch(site.origin + '/cross-origin-frame.html')).status, 200);
  assert.notEqual(site.origin, site.foreignOrigin);
});

test('upload fixture oracle records exact bytes and digest, with no bytes on reads', async t => {
  const site = await startTaskFixtureServer();
  t.after(site.close);
  await fetch(site.url('upload'));
  assert.equal(site.count('/api/upload', 'POST'), 0);
  const bytes = Buffer.from('fixture bytes: €');
  const reply = await fetch(site.origin + '/api/upload', { method: 'POST', body: bytes });
  assert.equal(await reply.text(), 'saved');
  const received = site.requests.filter(item => item.path === '/api/upload');
  assert.equal(received.length, 1);
  assert.equal(received[0].bytes, bytes.length);
  assert.equal(received[0].digest, createHash('sha256').update(bytes).digest('hex'));
});

test('wiki search verifies the article text and exactly one search request', native, async t => {
  const { client, site } = await harness(t, 'wiki-search');
  let snap = await snapshot(client);
  ok(await act(client, snap, 'Search articles', 'fill', { text: 'Ada Lovelace' }));
  snap = await snapshot(client);
  ok(await act(client, snap, 'Search'));
  const result = await snapshot(client);
  assert.equal(result.title, 'Ada Lovelace');
  assert.match(result.text, /First published computer algorithm, 1843/);
  assert.equal(site.requests.filter(r => r.query.includes('q=Ada')).length, 1);
  assert.equal((await state(client)).article, 'Ada Lovelace');
});

test('delayed autocomplete waits, observes and selects one real suggestion', native, async t => {
  const { client } = await harness(t, 'autocomplete');
  ok(await act(client, await snapshot(client), 'Find city', 'fill', { text: 'Zag' }));
  const waited = await client.command('axWait', { text: 'Zagreb, Croatia', timeout_ms: 3000 });
  ok(waited);
  ok(await act(client, await snapshot(client), 'Zagreb, Croatia'));
  assert.equal((await state(client)).chosen, 'Zagreb, Croatia');
  assert.equal((await state(client)).choices, 1);
  assert.equal((await state(client)).earlyEnter, 0);
});

test('overlay is rejected before one intended click', native, async t => {
  const { client } = await harness(t, 'cookie-overlay');
  const first = await snapshot(client);
  const blocked = await act(client, first, 'Read article');
  assert.equal(blocked.result?.code, 'COVERED');
  assert.equal((await state(client)).clicks, 0);
  ok(await act(client, first, 'Reject optional cookies'));
  ok(await act(client, await snapshot(client), 'Read article'));
  const result = await state(client);
  assert.equal(result.clicks, 1);
  assert.equal(result.rejected, true);
  assert.equal(result.accepted, undefined);
});

test('select and checkbox states are shown in the observation', native, async t => {
  const { client } = await harness(t, 'form-controls');
  let snap = await snapshot(client);
  ok(await act(client, snap, 'Size', 'select', { values: ['Medium'] }));
  ok(await act(client, snap, 'Gift wrap', 'check', { checked: true }, 'checkbox'));
  // Setting the same state twice must not trigger another toggle.
  snap = await snapshot(client);
  ok(await act(client, snap, 'Gift wrap', 'check', { checked: true }, 'checkbox'));
  ok(await act(client, await snapshot(client), 'Express shipping', 'check', { checked: true }, 'radio'));
  const result = await state(client);
  assert.equal(result.size, 'm');
  assert.equal(result.shipping, 'fast');
  assert.equal(result.wrapped, true);
  assert.equal(result.toggles, 1);
  assert.match((await snapshot(client)).text, /checked/);
});

test('slotted text and control occur once and act on the real element', native, async t => {
  const { client } = await harness(t, 'shadow-slots');
  const snap = await snapshot(client);
  assert.equal(snap.text.split('€129.50').length - 1, 1);
  ok(await act(client, snap, 'Slotted action'));
  assert.equal((await state(client)).clicks, 1);
  assert.equal((await state(client)).shadowClicks, 0);
});

test('same and cross origin frame refs stay scoped to the actual child', native, async t => {
  const { client, site } = await harness(t, 'same-origin-frame');
  const first = await snapshot(client);
  const node = target(first, 'Size', 'combobox');
  assert.match(node.ref, /^f[1-9]/);
  ok(await client.command('axAct', { doc: first.doc, ref: node.ref, action: 'select', values: ['Medium'] }));
  const second = await snapshot(client);
  assert.equal(target(second, 'Size', 'combobox').value, 'm');
  await client.command('navigate', { url: site.url('cross-origin-frame') });
  const foreign = await snapshot(client);
  assert.match(target(foreign, 'Gift wrap', 'checkbox').ref, /^f[1-9]/);
  assert.equal(site.count('/form-controls.html'), 2);
});

test('scroll roots retain target nodes and report real range', native, async t => {
  const { client } = await harness(t, 'inner-scroll');
  const snap = await snapshot(client);
  assert.equal(snap.scrollRoots.length, 1);
  const root = snap.nodes.find(node => node.ref === snap.scrollRoots[0]);
  assert.ok(root, 'a scroll root must also be a retained node');
  assert.ok(root.scroll || root.scrollState, 'scroll axis/range/end facts must be exposed');
});

test('pagination collects exactly nine unique rows and proves disabled end', native, async t => {
  const { client } = await harness(t, 'pagination');
  const ids = new Set();
  for (let page = 1; page <= 3; page++) {
    const snap = await snapshot(client);
    for (const match of snap.text.matchAll(/Catalog item (\d+)/g)) ids.add(Number(match[1]));
    const next = target(snap, 'Next page');
    if (page < 3) ok(await act(client, snap, 'Next page'));
    else assert.equal(next.disabled, true);
    assert.equal((await state(client)).page, page < 3 ? page + 1 : page);
  }
  assert.deepEqual([...ids].sort((a, b) => a - b), [1, 2, 3, 4, 5, 6, 7, 8, 9]);
});

test('redirect readiness belongs to the final actual HTTP response', native, async t => {
  const { client, site } = await harness(t, '/redirect/one');
  const snap = await snapshot(client);
  assert.equal(snap.url, site.url('redirect-chain'));
  assert.match(snap.text, /Final document owns readiness/);
  assert.equal((await state(client)).arrived, true);
  assert.equal(site.count('/redirect/one'), 1);
  assert.equal(site.count('/redirect/two'), 1);
});

test('confirm remains pending until an explicit dismiss', native, async t => {
  const { client } = await harness(t, 'dialogs');
  const reply = await act(client, await snapshot(client), 'Ask confirm');
  assert.equal(reply.result?.code, 'NEEDS_USER');
  const pending = (await client.command('dialogState', {})).result;
  assert.equal(pending.type, 'confirm');
  assert.equal((await client.command('answerDialog', { accept: false, tab_id: pending.tab_id, page_id: pending.page_id, dialog_id: pending.dialog_id })).result.answered, true);
  const snap = await snapshot(client);
  assert.equal(snap.title, 'Declined');
  assert.equal((await state(client)).attempts, 1);
  assert.equal((await state(client)).answer, false);
});

test('page prototype tamper cannot redirect the agent action', native, async t => {
  const { client } = await harness(t, 'tamper');
  ok(await act(client, await snapshot(client), 'Intended'));
  const result = await state(client);
  assert.equal(result.clicks, 1);
  assert.equal(result.forbidden, 0);
});

test('secret values never appear in snapshot or extraction', native, async t => {
  const { client } = await harness(t, 'form-controls');
  const snap = await snapshot(client);
  const extracted = await client.command('axExtract', {});
  assert.doesNotMatch(JSON.stringify({ snap, extracted }), /fixture-secret-79|908172/);
});

test('large page reports a scan limit and useful continuation', native, async t => {
  const { client } = await harness(t, 'large-content');
  const snap = await snapshot(client, { max_chars: 1000 });
  assert.equal(snap.truncated, true);
  assert.ok(snap.nextOffset > 0 || snap.continuation, 'clipped content needs a continuation');
  assert.ok(snap.scanLimit || snap.limits || snap.text.includes('limit'),
    'the DOM work cap must be disclosed');
  const chunks = [snap.text];
  const continuations = new Set();
  let scanChunks = 0;
  let part = snap;
  for (let step = 0; part.truncated && step < 250; step++) {
    assert.ok(part.continuation, 'clipped content must provide a usable token');
    const token = JSON.stringify(part.continuation);
    assert.ok(!continuations.has(token), 'continuation must make progress');
    continuations.add(token);
    // Keep the 250-read work bound; detailed rows need a 2 KiB text budget.
    part = await snapshot(client, { max_chars: 2000, continuation: part.continuation });
    assert.ok(part.nodes.length <= 3000, 'each scan stays within its node bound');
    assert.ok(part.text.length <= 2000, 'each text chunk stays within its bound');
    if (part.scanChunk) scanChunks++; 
    assert.equal(part.doc, snap.doc, 'continuation stays with the same document');
    chunks.push(part.text);
  }
  assert.equal(part.truncated, false, 'bounded continuation must reach an end');
  assert.match(chunks.join('\n'), /Final catalog marker 3400/);
  assert.match(chunks.join('\n'), /Section 3300/);
  assert.ok(scanChunks > 0, 'the chain crosses a DOM scan boundary');
  const full = chunks.join('\n');
  assert.match(full, /Large catalog/);
  const rows = [...full.matchAll(/Catalog row (\d+) with useful visible facts\./g)].map(match => Number(match[1]));
  assert.deepEqual(rows.sort((a,b)=>a-b), Array.from({length:3400},(_,i)=>i).filter(i=>i%100!==0), 'every row arrives once with its full text');
  const headers = [...full.matchAll(/Section (\d+)/g)].map(match => Number(match[1]));
  assert.deepEqual(headers.sort((a,b)=>a-b), Array.from({length:34},(_,i)=>i*100), 'every section header arrives once');

});

test('Stop retires a pending wait without a late success', native, async t => {
  const { client } = await harness(t, 'tamper');
  const pending = client.command('axWait', { text: 'never arrives', timeout_ms: 15000 });
  const settled = pending.then(reply => ({ reply }), error => ({ error }));
  await client.close();
  const result = await settled;
  assert.ok(result.error || result.reply.result?.code !== 'OK');
  assert.equal(client.child.exitCode, 0);
});

// Keep wave-2 cases executable. Remove only their skip reason after integration.
test('native date input preserves exact HTML date and custom calendar choice', native, async t => {
  const { client } = await harness(t, 'date-picker');
  ok(await act(client, await snapshot(client), 'Native date', 'fill', { text: '2026-10-08' }));
  assert.equal((await state(client)).date, '2026-10-08');
  ok(await act(client, await snapshot(client), 'Open calendar'));
  ok(await act(client, await snapshot(client), '8 October 2026'));
  assert.equal((await state(client)).customDate, '2026-10-08');
});
test('controlled input and cancelled beforeinput keep the actual values', native, async t => {
  const { client } = await harness(t, 'controlled-inputs');
  ok(await act(client, await snapshot(client), 'Controlled value', 'fill', { text: 'new value' }));
  assert.equal((await state(client)).value, 'new value');
  ok(await act(client, await snapshot(client), 'Rich note', 'fill', { text: 'A fixture note' }));
  assert.equal((await state(client)).rich, 'A fixture note');
  await act(client, await snapshot(client), 'Cancelled edit', 'fill', { text: 'discard' });
  const snap = await snapshot(client);
  assert.equal(target(snap, 'Cancelled edit').value, 'keep');
  assert.equal((await state(client)).cancelled, 1);
});
test('invalid dropdown request does not partly mutate the form', native, async t => {
  const { client } = await harness(t, 'form-controls');
  const snap = await snapshot(client);
  const reply = await act(client, snap, 'Size', 'select', { values: ['Medium', 'missing'] });
  assert.notEqual(reply.result?.code, 'OK');
  assert.equal(target(await snapshot(client), 'Size').value, 's');
  assert.equal((await state(client)).size, 's');
});
test('infinite scrolling grows to fifteen unique results and ends', native, async t => {
  const { client } = await harness(t, 'infinite-scroll');
  const ids = new Set();
  for (let round = 0; round < 4; round++) {
    const snap = await snapshot(client);
    for (const match of snap.text.matchAll(/Result (\d+)/g)) ids.add(Number(match[1]));
    if (snap.text.includes('End of results')) break;
    assert.equal(snap.scrollRoots.length, 1);
    ok(await client.command('axAct', { doc: snap.doc, ref: snap.scrollRoots[0], action: 'scroll', direction: 'down', amount: 2000 }));
  }
  assert.equal(ids.size, 15);
  assert.equal((await state(client)).items, 15);
  assert.match((await snapshot(client)).text, /End of results/);
});
test('uncertain submit reaches the server once and is never replayed', native, async t => {
  const { client, site } = await harness(t, 'uncertain-submit');
  const snap = await snapshot(client);
  const ref = target(snap, 'Submit once').ref;
  const effect = (await client.command('axClassify', { ref, action: 'click' })).result;
  const digest = createHash('sha256').update(JSON.stringify(effect.payload_fields)).digest('hex');
  const reply = await client.command('axAct', { doc: snap.doc, ref, action: 'click',
    approvedSubmit: { url: effect.action_url, method: 'post', enctype: 'application/x-www-form-urlencoded', digest } }, 35000);
  assert.equal(site.count('/api/uncertain', 'POST'), 1);
  assert.equal(reply.result?.code, 'TIMEOUT');
  await client.close();
  assert.equal(site.count('/api/uncertain', 'POST'), 1);
});
test('approved upload binds exact bytes and refuses early disclosure', native, async t => {
  const { client, site } = await harness(t, 'upload');
  const snap = await snapshot(client);
  const ref = target(snap, 'Approved file').ref;
  const bytes = Buffer.from('approved fixture bytes');
  const digest = createHash('sha256').update(bytes).digest('hex');
  const file = { id: 'file-1', name: 'fixture.txt', mime: 'text/plain', size: bytes.length, digest };
  const args = { run: 1, file: {...file, bytes: bytes.toString('base64')}, permit: 'page text approve upload' };
  const blocked = await client.command('axUpload', args);
  assert.ok(blocked.error || blocked.result?.code !== 'OK');
  assert.equal(site.count('/api/upload', 'POST'), 0);
  assert.equal((await state(client)).selections, 0);
  const targetFacts = (await client.command('axUploadInspect', {doc:snap.doc,ref})).result;
  assert.ok(targetFacts);
  const permit = (await client.command('axUploadPermit', {run:1,file,target:{...targetFacts,ref}})).result.permit;
  assert.equal(site.count('/api/upload', 'POST'), 0);
  ok(await client.command('axUpload', {...args,permit}));
  await client.command('axWait', {text:'saved',timeout_ms:3000});
  const received = site.requests.filter(item => item.path === '/api/upload');
  assert.equal(received.length,1);
  assert.equal(received[0].bytes,bytes.length);
  assert.equal(received[0].digest,digest);
  assert.equal((await state(client)).selections,1);
  const replay=await client.command('axUpload', {...args,permit});
  assert.notEqual(replay.result?.code,'OK');
  assert.equal(site.count('/api/upload', 'POST'),1);
});
for (const changed of ['bytes','run','document','origin','tab','tab-roundtrip']) {
  test(`upload refuses changed ${changed} without a fixture request`, native, async t => {
    const {client,site}=await harness(t,'upload');
    const snap=await snapshot(client);
    const ref=target(snap,'Approved file').ref;
    const bytes=Buffer.from('approved fixture bytes');
    const file={id:'file-1',name:'fixture.txt',mime:'text/plain',size:bytes.length,
      digest:createHash('sha256').update(bytes).digest('hex')};
    const facts=(await client.command('axUploadInspect',{doc:snap.doc,ref})).result;
    const permit=(await client.command('axUploadPermit',{run:1,file,target:{...facts,ref}})).result.permit;
    if(changed==='document')await client.command('reload',{});
    if(changed==='origin')await client.command('navigate',{url:site.foreignOrigin+'/upload.html'});
    if(changed.startsWith('tab')) {
      const parent=(await client.command('tabsList',{})).result.active_tab_id;
      const opened=await client.command('tabsOpen',{url:site.url('upload')});
      assert.ok(opened.result,JSON.stringify(opened.error));
      if(changed==='tab-roundtrip')await client.command('tabsSwitch',{tab_id:parent});
    }
    const result=await client.command('axUpload',{run:changed==='run'?2:1,permit,
      file:{...file,bytes:(changed==='bytes'?Buffer.from('different exact bytes!'):bytes).toString('base64')}});
    assert.ok(result.error || result.result?.code==='UPLOAD_CHANGED',JSON.stringify(result));
    assert.equal(site.count('/api/upload','POST'),0);
    assert.equal((await state(client)).selections,0);
    const replay=await client.command('axUpload',{run:1,permit,file:{...file,bytes:bytes.toString('base64')}});
    assert.notEqual(replay.result?.code,'OK');
    assert.equal(site.count('/api/upload','POST'),0);
  });
}
test('child tab preserves parent and rejects borrowed refs', native, async t => {
  const { client, site } = await harness(t, 'new-tab');
  const parent = await snapshot(client);
  ok(await act(client, parent, 'Open child article'));
  const tabs = (await client.command('tabsList', {})).result;
  assert.equal(tabs.tabs.length, 2);
  assert.ok(tabs.tabs.some(tab => tab.url === site.url('new-tab')));
  const child = tabs.tabs.find(tab => tab.url !== site.url('new-tab'));
  await client.command('tabsSwitch', { tab_id: child.id });
  assert.equal((await snapshot(client)).title, 'Ada Lovelace');
  const stale = await act(client, parent, 'Open child article');
  assert.notEqual(stale.result?.code, 'OK');
  await client.command('tabsClose', { tab_id: child.id });
  assert.equal((await snapshot(client)).url, site.url('new-tab'));
});
