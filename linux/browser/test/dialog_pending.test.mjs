import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { test } from 'node:test';
import { runInNewContext } from 'node:vm';
import { fileURLToPath } from 'node:url';
import { AsyncLocalStorage } from 'node:async_hooks';
import { BrowserTabs } from '../tabs.mjs';
import { EventEmitter } from 'node:events';
import { browserIsAvailable, DriverClient,
  NATIVE_TEST_TIMEOUT_MS } from './support.mjs';

// The gate may point the other fixtures at a previously installed bundle.
const driverPath = fileURLToPath(new URL('../driver.mjs', import.meta.url));
const source = await readFile(driverPath, 'utf8');
function productionFunction(start, end) {
  const begin = source.indexOf(start);
  const finish = source.indexOf(end, begin);
  assert.ok(begin >= 0 && finish > begin);
  return source.slice(begin, finish);
}

// Use the real receipt, queue and dispatch code so the race needs no sleeps.
function runtime() {
  const replies = [], effects = [];
  const owner = { id: 'tab', navigationSettlementFailed: false };
  const state = {
    nativeOwnerAdmitted: true, pending: { type: 'confirm' },
    initialized: true, initializeAttempted: false, closing: false,
    commandRunning: false, lastCommandId: 0, browserSession: undefined,
    queuedCommands: [], OWN: Object.prototype.hasOwnProperty,
    isPlainObject: value => value !== null && typeof value === 'object',
    validCommand: () => true, hasOnlyKeys: () => true,
    validateEmptyParams: () => {}, clearTimeout,
    DriverError: class extends Error {
      constructor(code) { super(code); this.code = code; }
    },
    sendError: async (id, error) => { replies.push({ id, error: error.code }); },
    sendResult: async (id, result) => { replies.push({ id, result }); },
    closeFromCommand: async id => { state.closing = true; replies.push({ id, closed: true }); },
    settleBlockedPrimaryNavigations: async () => {},
    tabState: () => owner, tabExecution: new AsyncLocalStorage(),
    tabOwners: new Map([['tab', owner]]),
    navigate: async params => { effects.push(params); return { navigated: true }; },
    tabCommand: async method => ({ method }),
  };
  state.tabs = { activeId: 'tab', pendingDialog: () => state.pending,
    settle: async () => {} };
  runInNewContext([
    productionFunction('function handleInputValue(', 'function handleLine('),
    productionFunction('async function drainCommands(', 'async function initialize('),
  ].join('\n'), state);
  return { state, replies, effects };
}

test('calls received during a dialog are refused before an answer can unblock them', async () => {
  const { state, replies, effects } = runtime();
  state.commandRunning = true;
  state.handleInputValue({ id: 1, method: 'navigate', params: { url: 'https://fixture.invalid/' } });
  assert.equal(state.queuedCommands.length, 0, 'a refused page call must never enter the queue');
  state.pending = undefined;
  state.commandRunning = false;
  await state.drainCommands();
  assert.deepEqual(replies, [{ id: 1, error: 'dialog_pending' }]);
  assert.deepEqual(effects, []);
});

test('a dialog that opens while a command waits in the queue blocks dispatch', async () => {
  const { state, replies, effects } = runtime();
  state.pending = undefined;
  state.commandRunning = true;
  state.handleInputValue({ id: 1, method: 'navigate', params: {} });
  assert.equal(state.queuedCommands.length, 1);
  state.pending = { type: 'confirm' };
  state.commandRunning = false;
  await state.drainCommands();
  assert.deepEqual(replies, [{ id: 1, error: 'dialog_pending' }]);
  assert.deepEqual(effects, []);
});

test('tab controls and close stay available while page calls are blocked', async () => {
  const { state, replies } = runtime();
  for (const method of ['tabsList', 'tabsSwitch', 'tabsClose', 'tabsOpen']) {
    assert.equal((await state.executeCommand(method, {})).method, method);
  }
  state.handleInputValue({ id: 1, method: 'close', params: {} });
  assert.equal(replies.at(-1).closed, true);
});

test('the real tab owner keeps its dialog fence until the native answer settles', async t => {
  const context = new EventEmitter();
  context.pages = () => [];
  context.newCDPSession = async () => Object.assign(new EventEmitter(), { send: async () => ({}) });
  context.newPage = async () => {
    const page = new EventEmitter();
    page.url = () => 'about:blank';
    page.opener = async () => null;
    page.close = async () => page.emit('close');
    context.emit('page', page);
    return page;
  };
  const tabs = await BrowserTabs.create({context, runId: 1, sessionId: 'dialog-test',
    installGuards: async () => {}, retainDialogs: true});
  t.after(() => tabs.closeAll());
  const tab = await tabs.open();
  let release;
  const held = new Promise(resolve => { release = resolve; });
  tabs.pageFor(tab.id).emit('dialog', {type: () => 'confirm', message: () => 'test',
    accept: () => held, dismiss: async () => {}});
  const pending = tabs.pendingDialog(tab.id);
  const answer = tabs.answerDialog(tab.id, pending.id, {accept: true});
  assert.ok(tabs.pendingDialog(tab.id));
  await assert.rejects(tabs.answerDialog(tab.id, pending.id, {accept: true}), /tab_stale_dialog/);
  release();
  assert.equal((await answer).answered, true);
  assert.equal(tabs.pendingDialog(tab.id), undefined);
});

const executable = process.env.UNBOUND_TEST_CHROMIUM;
const available = executable ? await browserIsAvailable(executable) : false;
if (executable) assert.ok(available, 'requested reviewed Chromium must exist');

test('native dialog refuses buffered reads and actions without late page effects', {
  skip: !available && 'explicit pinned Chromium required',
  timeout: NATIVE_TEST_TIMEOUT_MS,
}, async t => {
  let effects = 0;
  const server = createServer((request, response) => {
    if (request.url === '/effect') effects += 1;
    response.setHeader('Content-Type', 'text/html');
    response.end('<!doctype html><button onclick="confirm(\'Continue?\')">Confirm</button>' +
      '<button onclick="fetch(\'/effect\')">Effect</button>');
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const client = new DriverClient({ authorize: () => ({ allow: true }) });
  t.after(async () => {
    if (client.child.exitCode === null) client.child.kill('SIGKILL');
    await client.exit;
    server.closeAllConnections();
    await new Promise(resolve => server.close(resolve));
  });
  await client.start({ executable, agentName: '__ubcAx_dialog_pending' });
  const url = `http://127.0.0.1:${server.address().port}/`;
  await client.command('navigate', { url });
  const snapshot = (await client.command('axSnapshot', {})).result;
  const confirm = snapshot.nodes.find(node => node.name === 'Confirm');
  const effect = snapshot.nodes.find(node => node.name === 'Effect');
  assert.ok(confirm && effect);
  const opened = await client.command('axAct', {
    doc: snapshot.doc, ref: confirm.ref, action: 'click',
  });
  assert.equal(opened.result.code, 'NEEDS_USER');
  const pending = (await client.command('dialogState', {})).result;
  assert.equal(pending.pending, true);
  const commands = [
    ['axAct', { doc: snapshot.doc, ref: effect.ref, action: 'click' }],
    ['axSnapshot', {}], ['axExtract', {}], ['screenshot', {}],
    ['navigate', { url: `${url}effect` }],
  ].map(([method, params]) => ({ id: client.nextId++, method, params }));
  const answer = { id: client.nextId++, method: 'answerDialog', params: { accept: false, tab_id: pending.tab_id, page_id: pending.page_id, dialog_id: pending.dialog_id } };
  // One write fixes receipt order even if answering lets Chromium resume fast.
  client.writeRaw([...commands, answer].map(command => JSON.stringify(command) + '\n').join(''));
  for (const command of commands) {
    const response = await client.waitFor(message => message.id === command.id);
    assert.deepEqual(response.error, { code: 'dialog_pending' });
    assert.equal(response.result, undefined);
  }
  assert.equal((await client.waitFor(message => message.id === answer.id)).result.answered, true);
  const after = await client.command('axSnapshot', {});
  assert.equal(after.error, undefined);
  assert.equal(effects, 0);
  const retry = await client.command('navigate', { url: `${url}effect` });
  assert.equal(retry.error, undefined);
  assert.equal(effects, 1, 'only the explicit retry may reach the effect endpoint');
  await client.close();
});
