import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { EventEmitter } from 'node:events';
import { setTimeout as delay } from 'node:timers/promises';
import { test } from 'node:test';
import { chromium } from 'playwright-core';
import { BrowserTabs, TabCleanupError } from '../tabs.mjs';
import { startTaskFixtureServer } from './task_fixture_server.mjs';
import { browserIsAvailable, NATIVE_TEST_TIMEOUT_MS } from './support.mjs';

const executable = process.env.UNBOUND_TEST_CHROMIUM || '/snap/bin/chromium';
const available = await browserIsAvailable(executable);
if (process.env.UNBOUND_TEST_CHROMIUM) assert.ok(available);
const options = available ? { timeout: NATIVE_TEST_TIMEOUT_MS } :
  { skip: 'test Chromium is not executable' };

async function fixture(t, deny = () => false) {
  const browser = await chromium.launch({ executablePath: executable,
    chromiumSandbox: true, headless: true,
    ignoreDefaultArgs: ['--disable-popup-blocking'] });
  t.after(() => browser.close());
  const context = await browser.newContext({ serviceWorkers: 'block',
    permissions: [] });
  const decisions = [];
  const pending = new Set();
  const failures = [];
  const tabs = await BrowserTabs.create({ context, runId: 7, sessionId: 'run-7',
    installGuards: async (guarded, { isStopping }) => {
      assert.equal(guarded, context);
      // Match driver.mjs: browser-wide Fetch, not a page route (which misses
      // the child's initial request). URL/DNS admission is injected by tests.
      const session = await browser.newBrowserCDPSession();
      session.on('Fetch.requestPaused', event => {
        const blocked = isStopping() || deny(event.request.url);
        decisions.push({ url: event.request.url, blocked });
        const task = session.send(blocked ? 'Fetch.failRequest' : 'Fetch.continueRequest', {
          requestId: event.requestId,
          ...(blocked ? { errorReason: 'BlockedByClient' } : {}),
        });
        pending.add(task);
        task.then(() => pending.delete(task), error => {
          pending.delete(task); failures.push(error);
        });
      });
      await session.send('Fetch.enable', {
        patterns: [{ urlPattern: '*', requestStage: 'Request' }],
      });
    },
  });
  return { tabs, context, decisions, async assertGuard() {
    await Promise.all([...pending]); assert.deepEqual(failures, []);
  } };
}

for (const kind of ['plain _blank', '_blank', 'window.open']) {
  test(`${kind} retains child, parent and native opener flow`, options, async t => {
    const site = await startTaskFixtureServer();
    t.after(site.close);
    const { tabs, decisions, assertGuard } = await fixture(t);
    const parent = await tabs.open({ url: site.url('new-tab') });
    const page = tabs.pageFor(parent.id);
    const childPromise = page.waitForEvent('popup');
    if (kind === '_blank' || kind === 'plain _blank') {
      // target=_blank implicitly sets noopener. Use rel=opener to explicitly
      // test the supported opener-linked variant as well as child retention.
      if (kind === '_blank') await page.locator('a').evaluate(link => link.rel = 'opener');
      await page.locator('a').click();
    } else { await page.locator('button').click(); }
    const childPage = await childPromise;
    await childPage.waitForLoadState('domcontentloaded');
    await tabs.settle();
    const child = tabs.list().find(tab => tab.id !== parent.id);
    assert.ok(child);
    assert.equal(child.openerId, parent.id);
    assert.equal(tabs.pageFor(child.id), childPage);
    assert.equal(page.isClosed(), false);
    assert.equal(await page.title(), 'new-tab');
    assert.equal(tabs.activePage, page);
    if (kind === 'plain _blank') {
      assert.equal(await childPage.evaluate(() => window.opener === null), true);
    } else {
      await childPage.evaluate(() => window.opener.postMessage('child-ok', location.origin));
      await page.waitForFunction(() => taskState.message === 'child-ok');
    }
    assert.ok(decisions.some(item => item.url.includes('/wiki-search.html') && !item.blocked));
    await tabs.close(child.id);
    assert.equal(page.isClosed(), false);
    assert.equal(tabs.list().length, 1);
    await assertGuard();
    await tabs.closeAll();
  });
}

test('popup first request and redirect to a private host never hit it', options, async t => {
  const hits = [];
  const server = createServer((request, response) => {
    hits.push(request.url);
    if (request.url === '/redirect') {
      response.writeHead(302, { Location: `http://127.0.0.1:${server.address().port}/private` }).end();
    } else {
      response.setHeader('Content-Type', 'text/html');
      response.end('<title>parent</title>');
    }
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise(resolve => { server.close(resolve); server.closeAllConnections(); }));
  // The fixture-only parent allowlist is localhost. A child addressing the
  // same listener by private IP must still fail the injected host admission.
  const base = `http://localhost:${server.address().port}`;
  const privateBase = `http://127.0.0.1:${server.address().port}`;
  const { tabs, decisions, assertGuard } = await fixture(t,
    url => new URL(url).hostname === '127.0.0.1');
  const parent = await tabs.open({ url: base });
  for (const target of [privateBase + '/private', base + '/redirect']) {
    const childEvent = tabs.activePage.waitForEvent('popup');
    await tabs.activePage.evaluate(url => window.open(url), target);
    const child = await childEvent;
    await child.waitForLoadState('domcontentloaded');
    await tabs.settle();
    assert.equal(child.isClosed(), false);
  }
  assert.equal(hits.includes('/private'), false);
  assert.equal(hits.filter(path => path === '/redirect').length, 1);
  assert.equal(decisions.filter(item => item.blocked && item.url.endsWith('/private')).length, 2);
  assert.equal(await tabs.pageFor(parent.id).title(), 'parent');
  await assertGuard();
  await tabs.closeAll();
});

test('background native confirm stays pending until its exact answer', options, async t => {
  const { tabs } = await fixture(t);
  const parent = await tabs.open();
  const child = await tabs.open({ activate: false });
  const effect = tabs.pageFor(child.id).evaluate(() => { document.title = confirm('Continue?') ? 'yes' : 'no'; });
  let settled = false;
  effect.then(() => { settled = true; });
  for (let attempt = 0; !tabs.pendingDialog(child.id) && attempt < 100; attempt++) await delay(10);
  const dialog = tabs.pendingDialog(child.id);
  assert.ok(dialog);
  await delay(50);
  assert.equal(settled, false);
  await assert.rejects(tabs.answerDialog(parent.id, dialog.id, { accept: true }),
    error => error.code === 'tab_wrong_owner');
  assert.equal(settled, false);
  await tabs.answerDialog(child.id, dialog.id, { accept: false });
  await effect;
  assert.equal(await tabs.pageFor(child.id).title(), 'no');
  await tabs.closeAll();
});

test('parent ref and permit cannot cross a tab, frame, switch or navigation', options, async t => {
  const { tabs } = await fixture(t);
  const parent = await tabs.open();
  const ref = tabs.bindReference(parent.id, { pageId: 'doc-a', frameId: 'frame-a', ref: 'e1' });
  const permit = tabs.mintPermit(ref, { operation: 'submit', digest: 'exact-body' });
  assert.equal(tabs.bindReference(parent.id,
    { pageId: 'doc-a', frameId: 'frame-a', ref: 'e1' }), ref);
  const child = await tabs.open();
  assert.throws(() => tabs.requireReference(child.id, ref), error => error.code === 'tab_wrong_owner');
  assert.throws(() => tabs.consumePermit(child.id, permit,
    { operation: 'submit', digest: 'exact-body' }), error => error.code === 'tab_wrong_owner');
  tabs.switchTo(parent.id);
  assert.throws(() => tabs.requireReference(parent.id, ref), error => error.code === 'tab_stale_reference');
  const fresh = tabs.bindReference(parent.id, { pageId: 'doc-a', frameId: 'frame-a', ref: 'e1' });
  assert.throws(() => tabs.requireReference(parent.id, fresh, { frameId: 'frame-b' }),
    error => error.code === 'tab_wrong_owner');
  await tabs.activePage.goto('data:text/html,<title>new document</title>');
  assert.throws(() => tabs.requireReference(parent.id, fresh), error => error.code === 'tab_stale_reference');
  await tabs.closeAll();
});

class NativePage extends EventEmitter {
  constructor(name) {
    super(); this.name = name; this.closes = 0; this.fail = false;
    this.documentSession = new EventEmitter();
    this.documentSession.send = async () => {};
  }
  url() { return 'about:blank'; }
  mainFrame() { return this; }
  async opener() { return null; }
  async close() {
    this.closes++;
    if (this.pending) await this.pending;
    if (this.fail) throw new Error('native_close_refused');
    this.emit('close');
  }
}
class NativeContext extends EventEmitter {
  constructor() { super(); this.created = []; this.guarded = false; }
  pages() { return []; }
  async newCDPSession(page) { return page.documentSession; }
  async newPage() {
    assert.equal(this.guarded, true, 'guard is ready before page creation');
    const page = new NativePage(`native-${this.created.length}`);
    this.created.push(page);
    this.emit('page', page);
    return page;
  }
}
async function nativeTabs(options = {}) {
  const context = new NativeContext();
  const tabs = await BrowserTabs.create({ context, runId: 7, sessionId: 'run-7',
    installGuards: async context => { context.guarded = true; }, ...options });
  return { context, tabs };
}

test('guard installation cannot be bypassed by constructing tabs directly', () => {
  assert.throws(() => new BrowserTabs({ context: new NativeContext(),
    runId: 7, sessionId: 'run-7' }), error => error.code === 'tab_guard_required');
});

test('selection identity changes across an A-B-A round trip and survives JSON', async t => {
  const { tabs } = await nativeTabs();
  t.after(() => tabs.closeAll());
  const parent = await tabs.open();
  const child = await tabs.open({ activate: false });
  const before = JSON.parse(JSON.stringify(tabs.selectionIdentity));
  tabs.switchTo(child.id);
  const away = JSON.parse(JSON.stringify(tabs.selectionIdentity));
  tabs.switchTo(parent.id);
  const back = JSON.parse(JSON.stringify(tabs.selectionIdentity));
  assert.equal(away, before + 1);
  assert.equal(back, away + 1);
  assert.notEqual(back, before);
  tabs.switchTo(parent.id);
  assert.equal(tabs.selectionIdentity, back, 'selecting the active tab is not a switch');
});

test('failed popup admission closes that exact child and preserves siblings', async () => {
  const { context, tabs } = await nativeTabs();
  const parent = await tabs.open();
  const child = new NativePage('unreadable-opener');
  child.opener = async () => { throw new Error('native_opener_unavailable'); };
  context.emit('page', child);
  await tabs.settle();
  assert.equal(child.closes, 1);
  assert.deepEqual(tabs.list().map(tab => tab.id), [parent.id]);
  assert.equal(tabs.cleanupDebt.size, 0);
  assert.equal(tabs.drainFaults()[0].message, 'native_opener_unavailable');
  const refused = new NativePage('unreadable-and-unclosable');
  refused.opener = child.opener;
  refused.fail = true;
  context.emit('page', refused);
  await tabs.settle();
  assert.deepEqual([...tabs.cleanupDebt.values()], [refused]);
  assert.ok(tabs.drainFaults()[0] instanceof TabCleanupError);
  refused.fail = false;
  await tabs.closeAll();
});

test('Stop closes siblings and retains only the exact failed native handle', async () => {
  const { tabs } = await nativeTabs();
  const parent = await tabs.open();
  const child = await tabs.open();
  const parentPage = tabs.pageFor(parent.id);
  const childPage = tabs.pageFor(child.id);
  childPage.fail = true;
  await assert.rejects(tabs.closeAll(), error => {
    assert.ok(error instanceof TabCleanupError);
    assert.deepEqual([...error.failures.keys()], [child.id]);
    return true;
  });
  assert.equal(parentPage.closes, 1);
  assert.deepEqual(tabs.cleanupDebt, new Map([[child.id, childPage]]));
  assert.equal(tabs.activePage, undefined);
  await assert.rejects(tabs.open(), error => error.code === 'tab_retired');
  childPage.fail = false;
  await tabs.closeAll();
  assert.equal(parentPage.closes, 1);
  assert.equal(childPage.closes, 2);
  assert.equal(tabs.cleanupDebt.size, 0);
});

test('timed-out close is unknown; retry joins the original native close', async () => {
  const { tabs } = await nativeTabs({ closeWithinMs: 10 });
  const child = await tabs.open();
  const page = tabs.pageFor(child.id);
  let finish;
  page.pending = new Promise(resolve => { finish = resolve; });
  await assert.rejects(tabs.close(child.id), error => error.code === 'tab_close_timed_out');
  await assert.rejects(tabs.close(child.id), error => error.code === 'tab_close_timed_out');
  assert.equal(page.closes, 1);
  assert.equal(tabs.cleanupDebt.get(child.id), page);
  finish();
  await delay(0);
  assert.equal(tabs.cleanupDebt.size, 0);
  await tabs.closeAll();
});

test('typed cap refuses creation and quarantine retains excess-popup close debt', async () => {
  const { context, tabs } = await nativeTabs({ maxTabs: 1 });
  const parent = await tabs.open();
  await assert.rejects(tabs.open(), error => error.code === 'tab_limit');
  assert.equal(context.created.length, 1);
  const excess = new NativePage('excess-popup');
  excess.fail = true;
  context.emit('page', excess);
  await tabs.settle();
  assert.equal(tabs.list().length, 1);
  assert.equal(tabs.list()[0].id, parent.id);
  assert.equal(tabs.cleanupDebt.size, 1);
  assert.equal([...tabs.cleanupDebt.values()][0], excess);
  assert.equal(tabs.drainFaults().length, 1);
  excess.fail = false;
  await tabs.closeAll();
});

test('download acknowledgment and console buffers cannot borrow another tab', async () => {
  const { tabs } = await nativeTabs();
  const parent = await tabs.open();
  const child = await tabs.open();
  const page = tabs.pageFor(parent.id);
  const download = {};
  page.emit('download', download);
  page.emit('console', { type: () => 'info', text: () => 'parent-only' });
  assert.deepEqual(tabs.takeDownloads(child.id), []);
  assert.deepEqual(tabs.console(child.id), []);
  assert.deepEqual(tabs.takeDownloads(parent.id), [download]);
  assert.deepEqual(tabs.takeDownloads(parent.id), []);
  assert.throws(() => tabs.acknowledgeDownload(child.id, download),
    error => error.code === 'tab_wrong_owner');
  tabs.requireDownload(parent.id, download);
  tabs.acknowledgeDownload(parent.id, download);
  assert.throws(() => tabs.requireDownload(parent.id, download),
    error => error.code === 'tab_wrong_owner');
  assert.deepEqual(tabs.console(parent.id), [{ type: 'info', text: 'parent-only' }]);
  await tabs.closeAll();
});


test('R1 native dialog replacement, failure and external close are exact', async () => {
  const { tabs } = await nativeTabs();
  const tab = await tabs.open();
  const page = tabs.pageFor(tab.id);
  const native = (fail = false) => ({ type: () => 'confirm', message: () => 'secret'.repeat(100),
    accept: async () => { if (fail) throw new Error('native rejected'); },
    dismiss: async () => { if (fail) throw new Error('native rejected'); } });
  page.emit('dialog', native());
  const old = tabs.pendingDialog(tab.id);
  page.emit('dialog', native());
  const next = tabs.pendingDialog(tab.id);
  assert.notEqual(next.id, old.id);
  await assert.rejects(tabs.answerDialog(tab.id, old.id, { accept: true }), e => e.code === 'tab_stale_dialog');
  tabs.dialogClosedExternally(tab.id, old.id);
  assert.equal(tabs.pendingDialog(tab.id).id, next.id);
  tabs.dialogClosedExternally(tab.id, next.id);
  assert.equal(tabs.pendingDialog(tab.id), undefined);
  for (const accept of [true, false]) {
    page.emit('dialog', native(true));
    const failing = tabs.pendingDialog(tab.id);
    await assert.rejects(tabs.answerDialog(tab.id, failing.id, { accept }), /native rejected/);
    assert.equal(tabs.pendingDialog(tab.id).unknown, true);
    await assert.rejects(tabs.answerDialog(tab.id, failing.id, { accept }), e => e.code === 'tab_stale_dialog');
    page.emit('dialog', native());
    await tabs.answerDialog(tab.id, tabs.pendingDialog(tab.id).id, { accept: false });
    assert.equal(tabs.pendingDialog(tab.id), undefined);
  }
  await tabs.closeAll();
});

function countedDialog() {
  const answers = { accepts: 0, dismisses: 0 };
  return { answers, native: { type: () => 'confirm', message: () => 'pending',
    accept: async () => { answers.accepts++; },
    dismiss: async () => { answers.dismisses++; } } };
}

test('T1 replacing a background dialog never answers either native dialog', async () => {
  const { tabs } = await nativeTabs();
  const tab = await tabs.open();
  const page = tabs.pageFor(tab.id);
  const old = countedDialog();
  const next = countedDialog();
  page.emit('dialog', old.native);
  const oldId = tabs.pendingDialog(tab.id).id;
  await tabs.open();
  page.emit('dialog', next.native);
  await delay(0);
  assert.deepEqual(old.answers, { accepts: 0, dismisses: 0 });
  assert.deepEqual(next.answers, { accepts: 0, dismisses: 0 });
  const nextId = tabs.pendingDialog(tab.id).id;
  assert.notEqual(nextId, oldId);
  await assert.rejects(tabs.answerDialog(tab.id, oldId, { accept: true }), e => e.code === 'tab_stale_dialog');
  await tabs.answerDialog(tab.id, nextId, { accept: false });
  assert.deepEqual(old.answers, { accepts: 0, dismisses: 0 });
  assert.deepEqual(next.answers, { accepts: 0, dismisses: 1 });
  await tabs.closeAll();
});

test('T1 external dialog close never sends a native answer', async () => {
  const { tabs } = await nativeTabs();
  const tab = await tabs.open();
  const page = tabs.pageFor(tab.id);
  const old = countedDialog();
  const next = countedDialog();
  page.emit('dialog', old.native);
  const oldId = tabs.pendingDialog(tab.id).id;
  assert.equal(tabs.dialogClosedExternally(tab.id, oldId), true);
  assert.equal(tabs.pendingDialog(tab.id), undefined);
  page.emit('dialog', next.native);
  const nextId = tabs.pendingDialog(tab.id).id;
  assert.equal(tabs.dialogClosedExternally(tab.id, oldId), false);
  assert.equal(tabs.pendingDialog(tab.id).id, nextId);
  assert.equal(tabs.dialogClosedExternally(tab.id, nextId), true);
  assert.equal(tabs.dialogClosedExternally(tab.id, nextId), false);
  await delay(0);
  assert.deepEqual(old.answers, { accepts: 0, dismisses: 0 });
  assert.deepEqual(next.answers, { accepts: 0, dismisses: 0 });
  await tabs.closeAll();
});

test('R1 native answer timeout is unknown and late completion preserves next dialog', { timeout: 1000 }, async t => {
  const keepAlive = setInterval(() => {}, 100);
  t.after(() => clearInterval(keepAlive));
  const { tabs } = await nativeTabs({ closeWithinMs: 10 });
  const tab = await tabs.open();
  const page = tabs.pageFor(tab.id);
  let finish;
  page.emit('dialog', { type: () => 'confirm', message: () => 'first',
    accept: () => new Promise(resolve => { finish = resolve; }) });
  const old = tabs.pendingDialog(tab.id);
  await assert.rejects(tabs.answerDialog(tab.id, old.id, { accept: true }), e => e.code === 'tab_dialog_timed_out');
  assert.equal(tabs.pendingDialog(tab.id).unknown, true);
  page.emit('dialog', { type: () => 'confirm', message: () => 'next', dismiss: async () => {} });
  const next = tabs.pendingDialog(tab.id);
  finish();
  await delay(0);
  assert.equal(tabs.pendingDialog(tab.id).id, next.id);
  await tabs.answerDialog(tab.id, next.id, { accept: false });
  await tabs.closeAll();
});

test('R1 Chromium navigation while alert is pending can answer the next confirm', options, async t => {
  const server = createServer((req, res) => {
    res.setHeader('Content-Type', 'text/html');
    res.end(req.url === '/next'
      ? '<title>next</title><script>setTimeout(()=>{document.title=confirm("second")?"yes":"no"},100)</script>'
      : '<title>parent</title>');
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise(resolve => { server.close(resolve); server.closeAllConnections(); }));
  const base = `http://127.0.0.1:${server.address().port}`;
  const { tabs, context } = await fixture(t);
  const tab = await tabs.open({ url: base });
  const page = tabs.pageFor(tab.id);
  const cdp = await context.newCDPSession(page);
  const nativeEvent = page.waitForEvent('dialog');
  await page.evaluate(() => { setTimeout(() => alert('first'), 0); });
  for (let i = 0; !tabs.pendingDialog(tab.id) && i < 100; i++) await delay(10);
  const old = tabs.pendingDialog(tab.id);
  assert.ok(old);
  const native = await nativeEvent;
  const navigating = cdp.send('Page.navigate', { url: base + '/next' });
  // This Chromium keeps navigation behind its modal until the native owner
  // cancels it (as the shipped 30-second timer does). Do not notify the module:
  // the next document must replace the stale record without auto-accepting it.
  await native.dismiss();
  const navigation = await navigating;
  assert.equal(navigation.errorText, undefined);
  for (let i = 0; tabs.pendingDialog(tab.id)?.id === old.id && i < 200; i++) await delay(10);
  const next = tabs.pendingDialog(tab.id);
  assert.notEqual(next.id, old.id);
  await tabs.answerDialog(tab.id, next.id, { accept: false });
  assert.equal(await page.title(), 'no');
  await tabs.closeAll();
});

test('R1 external native auto-dismiss clears record without accepting confirm', options, async t => {
  const { tabs } = await fixture(t);
  const tab = await tabs.open();
  const page = tabs.pageFor(tab.id);
  const nativeEvent = page.waitForEvent('dialog');
  const effect = page.evaluate(() => { document.title = confirm('external') ? 'yes' : 'no'; });
  const native = await nativeEvent;
  const held = tabs.pendingDialog(tab.id);
  await native.dismiss();
  tabs.dialogClosedExternally(tab.id, held.id);
  await effect;
  assert.equal(tabs.pendingDialog(tab.id), undefined);
  assert.equal(await page.title(), 'no');
  await tabs.closeAll();
});

test('R2 self-reloading iframe preserves main refs and permits', options, async t => {
  const site = createServer((req, res) => {
    res.setHeader('Content-Type', 'text/html');
    res.end(req.url === '/frame' ? '<script>setTimeout(()=>location.reload(),50)</script>' : '<iframe src="/frame"></iframe>');
  });
  await new Promise(resolve => site.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise(resolve => { site.close(resolve); site.closeAllConnections(); }));
  const { tabs } = await fixture(t);
  const tab = await tabs.open({ url: `http://localhost:${site.address().port}` });
  const ref = tabs.bindReference(tab.id, { pageId: 'doc', frameId: 'main', ref: 'e1' });
  const permit = tabs.mintPermit(ref, { operation: 'submit', digest: 'body' });
  const observer = await tabs.activePage.context().newCDPSession(tabs.activePage);
  await observer.send('Page.enable');
  // A second CDP commit proves that the module has received the first one.
  for (let i = 0; i < 2; i++) await new Promise(resolve => {
    const committed = ({frame}) => { if (frame.parentId) { observer.off('Page.frameNavigated', committed); resolve(); } };
    observer.on('Page.frameNavigated', committed);
  });
  await observer.detach();
  tabs.requireReference(tab.id, ref);
  tabs.consumePermit(tab.id, permit, { operation: 'submit', digest: 'body' });
  await tabs.closeAll();
});

for (const [label, change] of [
  ['history.replaceState', () => history.replaceState(null, '', '#section-2')],
  ['history.pushState', () => history.pushState(null, '', '/results?page=2')],
  ['location.hash', () => { location.hash = 'top'; }],
]) {
  test(`R2b ${label} preserves document refs and permits`, options, async t => {
    const site = await startTaskFixtureServer();
    t.after(site.close);
    const { tabs } = await fixture(t);
    const tab = await tabs.open({ url: site.url('new-tab') });
    const page = tabs.pageFor(tab.id);
    await page.evaluate(() => { window.originalDocument = document; });
    const ref = tabs.bindReference(tab.id, { pageId: 'doc', frameId: 'main', ref: 'link' });
    const permit = tabs.mintPermit(ref, { operation: 'click', digest: 'link' });
    const navigated = page.waitForEvent('framenavigated');
    await page.evaluate(change);
    await navigated;
    assert.equal(await page.evaluate(() => window.originalDocument === document), true);
    tabs.requireReference(tab.id, ref);
    tabs.consumePermit(tab.id, permit, { operation: 'click', digest: 'link' });
    console.log(`${label}: ref=valid permit=ok`);
    await tabs.closeAll();
  });
}

test('R2b real document reload revokes refs and permits even at the same URL', options, async t => {
  const site = await startTaskFixtureServer();
  t.after(site.close);
  const { tabs } = await fixture(t);
  const tab = await tabs.open({ url: site.url('new-tab') });
  const page = tabs.pageFor(tab.id);
  await page.evaluate(() => { window.originalDocument = document; });
  const ref = tabs.bindReference(tab.id, { pageId: 'doc', frameId: 'main', ref: 'link' });
  const permit = tabs.mintPermit(ref, { operation: 'click', digest: 'link' });
  await page.goto(page.url(), { waitUntil: 'domcontentloaded' });
  assert.equal(await page.evaluate(() => window.originalDocument === document), false);
  assert.throws(() => tabs.requireReference(tab.id, ref), e => e.code === 'tab_stale_reference');
  assert.throws(() => tabs.consumePermit(tab.id, permit, { operation: 'click', digest: 'link' }),
    e => e.code === 'tab_stale_reference');
  await tabs.closeAll();
});

test('SF1 oldest refs and permits are evicted rather than wedging the tab', async () => {
  const { tabs } = await nativeTabs();
  const tab = await tabs.open();
  const bind = i => tabs.bindReference(tab.id, { pageId: 'doc', frameId: 'main', ref: String(i) });
  const first = bind(0);
  for (let i = 1; i <= 3000; i++) bind(i);
  assert.throws(() => tabs.requireReference(tab.id, first), e => e.code === 'tab_stale_reference');
  const fresh = bind(3000);
  const oldest = tabs.mintPermit(fresh, { operation: 'submit', digest: '0' });
  let latest;
  for (let i = 1; i <= 32; i++) latest = tabs.mintPermit(fresh, { operation: 'submit', digest: String(i) });
  assert.throws(() => tabs.consumePermit(tab.id, oldest, { operation: 'submit', digest: '0' }), e => e.code === 'tab_permit_mismatch');
  tabs.consumePermit(tab.id, latest, { operation: 'submit', digest: '32' });
  await tabs.closeAll();
});

test('SF2 download overflow cancels native work and exposes cancellation failure', async () => {
  const { tabs } = await nativeTabs();
  const tab = await tabs.open();
  const page = tabs.pageFor(tab.id);
  for (let i = 0; i < 32; i++) page.emit('download', {});
  let cancelled = 0;
  page.emit('download', { cancel: async () => { cancelled++; } });
  await tabs.settle();
  assert.equal(cancelled, 1);
  assert.equal(tabs.takeDownloads(tab.id).length, 32);
  assert.equal(tabs.drainFaults()[0].code, 'tab_buffer_limit');
  page.emit('download', { cancel: async () => { throw new Error('cancel rejected'); } });
  await tabs.settle();
  assert.equal(tabs.drainFaults().at(-1).message, 'cancel rejected');
  await tabs.closeAll();
});

test('SF3 dialog facts contain bounded message and numeric pageEpoch', async () => {
  const { tabs } = await nativeTabs();
  const tab = await tabs.open();
  tabs.pageFor(tab.id).emit('dialog', { type: () => 'confirm', message: () => 'x'.repeat(501) });
  const dialog = tabs.pendingDialog(tab.id);
  assert.equal(dialog.message, 'x'.repeat(500));
  assert.equal(typeof dialog.pageEpoch, 'number');
  assert.equal(Object.hasOwn(dialog, 'pageId'), false);
  await tabs.closeAll();
});


test('R1 delivered answer reports navigation and does not clear the next modal', async () => {
  const { tabs } = await nativeTabs();
  const tab = await tabs.open();
  const page = tabs.pageFor(tab.id);
  const next = { type: () => 'confirm', message: () => 'next', dismiss: async () => {} };
  page.emit('dialog', { type: () => 'confirm', message: () => 'first', accept: async () => {
    page.documentSession.emit('Page.frameNavigated', { frame: { id: 'main', loaderId: 'next' } });
    page.emit('dialog', next);
  } });
  const old = tabs.pendingDialog(tab.id);
  const result = await tabs.answerDialog(tab.id, old.id, { accept: true, pageEpoch: old.pageEpoch });
  assert.deepEqual(result, { answered: true, pageNavigated: true });
  assert.equal(tabs.pendingDialog(tab.id).message, 'next');
  await tabs.answerDialog(tab.id, tabs.pendingDialog(tab.id).id, { accept: false });
  await tabs.closeAll();
});

test('SF1 permit eviction is independent of reference eviction', async () => {
  const { tabs } = await nativeTabs();
  const tab = await tabs.open();
  const ref = tabs.bindReference(tab.id, { pageId: 'doc', frameId: 'main', ref: 'e1' });
  const first = tabs.mintPermit(ref, { operation: 'submit', digest: '0' });
  let last;
  for (let i = 1; i <= 32; i++) last = tabs.mintPermit(ref, { operation: 'submit', digest: String(i) });
  assert.throws(() => tabs.consumePermit(tab.id, first, { operation: 'submit', digest: '0' }), e => e.code === 'tab_permit_mismatch');
  tabs.consumePermit(tab.id, last, { operation: 'submit', digest: '32' });
  await tabs.closeAll();
});


test('R1 Stop refuses late native dialog success', async () => {
  const { tabs } = await nativeTabs();
  const tab = await tabs.open();
  let finish;
  tabs.pageFor(tab.id).emit('dialog', { type: () => 'confirm', message: () => 'pending',
    dismiss: () => new Promise(resolve => { finish = resolve; }) });
  const answering = tabs.answerDialog(tab.id, tabs.pendingDialog(tab.id).id, { accept: false });
  const refused = assert.rejects(answering, e => e.code === 'tab_unknown');
  await delay(0);
  await tabs.closeAll();
  finish();
  await refused;
});
