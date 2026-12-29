import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { rm, readFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { test } from 'node:test';
import { EventEmitter } from 'node:events';
import { runInNewContext } from 'node:vm';

import { browserIsAvailable, createBrowserFixtureDirectory, driverPath, DriverClient } from './support.mjs';

const executable = process.env.UNBOUND_TEST_CHROMIUM || '/snap/bin/chromium';
const available = await browserIsAvailable(executable);
if (process.env.UNBOUND_TEST_CHROMIUM) assert.ok(available);

for (const persistent of [false, true]) {
for (const actionApi of ['axAct', 'activate']) {
test(`${persistent ? 'persistent' : 'nonpersistent'} ${actionApi}: one exact approval admits one independent document POST`,
  available ? { timeout: 60_000 } : { skip: 'test Chromium is not executable' }, async t => {
    const posts = [];
    let siblingHits = 0;
    let deniedHits = 0;
    const server = createServer((request, response) => {
      response.setHeader('Content-Type', 'text/html');
      if (request.url === '/approved-sibling') {
        siblingHits += 1;
        response.end('<title>Approved sibling frame</title>');
      } else if (request.url?.startsWith('/denied-')) {
        deniedHits += 1;
        response.end('<title>Denied endpoint was reached</title>');
      } else if (request.method === 'POST') {
        const chunks = [];
        request.on('data', chunk => chunks.push(chunk));
        request.on('end', () => {
          posts.push({ path: request.url, digest: createHash('sha256')
            .update(Buffer.concat(chunks)).digest('hex') });
          // Two separate 200 completions, never a redirect or transport retry.
          response.end('<title>Received once</title>');
        });
      } else {
        response.end(`<title>Single approved action</title>
          <iframe name="first"></iframe><iframe name="second"></iframe>
          <iframe src="/approved-sibling"></iframe>
          <iframe src="http://127.0.0.2:${server.address().port}/denied-frame"></iframe>
          <img src="http://127.0.0.2:${server.address().port}/denied-image">
          <form id="approved" action="/received" method="post" target="first">
            <input name="message" value="fixed synthetic payload">
            <button type="submit">Submit once</button>
          </form><script>
            document.querySelector('form').addEventListener('submit', function(event) {
              event.preventDefault();
              this.submit();
              const duplicate = this.cloneNode(true);
              duplicate.target = 'second';
              document.body.appendChild(duplicate);
              duplicate.submit();
            });
          </script>`);
      }
    });
    await new Promise(resolve => server.listen(0, '0.0.0.0', resolve));
    t.after(() => {
      server.closeAllConnections();
      return new Promise(resolve => server.close(resolve));
    });
    const base = `http://127.0.0.1:${server.address().port}`;
    const profileDir = await createBrowserFixtureDirectory('browser-submit-owner-');
    const client = new DriverClient({ authorize: ({url}) => ({
      allow: new URL(url).hostname !== '127.0.0.2', reason: 'fixture_host_denied',
    }) });
    t.after(async () => {
      await client.close();
      await rm(profileDir, { recursive: true, force: true });
    });
    await client.start({ executable, persistent, profileDir,
      agentName: '__ubcAx_submit_replay', bridgeName: '__ubcAgent_submit_replay' });
    const navigation = await client.command('navigate', { url: base });
    assert.equal(navigation.error, undefined, `navigation failed: ${JSON.stringify(navigation)}`);
    assert.equal(navigation.result.url, `${base}/`);
    assert.ok(siblingHits > 0, 'approved sibling loads alongside empty children');
    assert.equal(deniedHits, 0, 'empty child allowance cannot admit remote requests');
    assert.ok(client.messages.some(message => message.event === 'authorize' &&
      new URL(message.url).hostname === '127.0.0.2'));
    if (actionApi === 'axAct') {
      const snapshot = (await client.command('axSnapshot', {})).result;
      const node = snapshot.nodes.find(node => node.name === 'Submit once');
      assert.ok(node, `fixture snapshot: ${JSON.stringify(snapshot)}`);
      const effect = (await client.command('axClassify', {
        ref: node.ref, action: 'click',
      })).result;
      await client.command('axAct', { doc: snapshot.doc, ref: node.ref,
        action: 'click', approvedSubmit: { url: effect.action_url, method: 'post',
          enctype: 'application/x-www-form-urlencoded',
          digest: createHash('sha256').update(JSON.stringify(effect.payload_fields), 'utf8').digest('hex') } });
    } else {
      const snapshot = JSON.parse((await client.command('inspect', {
        maxTextChars: 100, maxElements: 20,
      })).result);
      const node = snapshot.elements.find(node => node.label === 'Submit once');
      assert.ok(node, `fixture snapshot: ${JSON.stringify(snapshot)}`);
      const payload = JSON.parse((await client.command('submitPayload', {
        elementId: node.id,
      })).result);
      assert.equal(payload.ok, true);
      await client.command('activate', { elementId: node.id, approvedSubmit: {
        url: payload.url, method: payload.method, enctype: payload.enctype,
        digest: createHash('sha256').update(JSON.stringify(payload.fields), 'utf8').digest('hex'),
      } });
    }
    t.diagnostic(JSON.stringify({ postHits: posts.length,
      sameTarget: posts.every(post => post.path === '/received'),
      samePayload: posts.every(post => post.digest === posts[0].digest) }));
    assert.equal(posts.length, 1);
    assert.ok(client.messages.some(message => message.event === 'navigationBlocked' &&
      message.reason === 'browser_submit_payload_unverifiable'));
    await client.close();
  });
}
}

test('submit redirect lineage preserves exact writes and separately admits read redirects',
  available ? { timeout: 150_000 } : { skip: 'test Chromium is not executable' }, async t => {
    const hits = [];
    const server = createServer((request, response) => {
      const chunks = [];
      request.on('data', chunk => chunks.push(chunk));
      request.on('end', () => {
        const url = new URL(request.url, 'http://fixture.invalid');
        hits.push({ method: request.method, path: url.pathname,
          body: Buffer.concat(chunks).toString('utf8') });
        response.setHeader('Content-Type', 'text/html');
        if (url.pathname === '/form') {
          response.end(`<title>Approved redirect</title>
            <form action="/write-${url.searchParams.get('case')}" method="post">
              <input name="message" value="fixed synthetic payload">
              <button type="submit">Submit redirect</button>
            </form>`);
          return;
        }
        const repeated = hits.filter(hit => hit.path === url.pathname && hit.method === 'POST').length;
        const status = url.pathname.match(/^\/write-(307|308)$/);
        if (status && repeated === 1) {
          response.writeHead(Number(status[1]), { Location: url.pathname });
        } else if (url.pathname === '/write-read') {
          response.writeHead(303, { Location: '/read-finish' });
        } else if (url.pathname === '/write-changed') {
          response.writeHead(307, { Location: '/unapproved-write' });
        } else if (url.pathname === '/write-cross') {
          response.writeHead(308, { Location: `http://127.0.0.3:${server.address().port}/unapproved-cross` });
        } else if (url.pathname === '/write-denied') {
          response.writeHead(303, { Location: `http://127.0.0.2:${server.address().port}/denied-read` });
        }
        response.end('<title>Redirect finished</title>');
      });
    });
    await new Promise(resolve => server.listen(0, '0.0.0.0', resolve));
    t.after(() => {
      server.closeAllConnections();
      return new Promise(resolve => server.close(resolve));
    });
    const base = `http://127.0.0.1:${server.address().port}`;
    const client = new DriverClient({ authorize: ({ url }) => ({
      allow: new URL(url).hostname !== '127.0.0.2', reason: 'fixture_host_denied',
    }) });
    t.after(async () => {
      if (client.child.exitCode === null) await client.close();
    });
    await client.start({ executable, agentName: '__ubcAx_submit_redirect' });
    async function submit(kind) {
      const navigation = await client.command('navigate', { url: `${base}/form?case=${kind}` });
      assert.equal(navigation.error, undefined, `navigation failed: ${JSON.stringify(navigation)}`);
      const snapshot = (await client.command('axSnapshot', {})).result;
      const node = snapshot.nodes.find(node => node.name === 'Submit redirect');
      assert.ok(node, `fixture snapshot: ${JSON.stringify(snapshot)}`);
      const effect = (await client.command('axClassify', {
        ref: node.ref, action: 'click',
      })).result;
      return client.command('axAct', { doc: snapshot.doc, ref: node.ref,
        action: 'click', approvedSubmit: {
          url: effect.action_url, method: 'post', enctype: 'application/x-www-form-urlencoded',
          digest: createHash('sha256').update(JSON.stringify(effect.payload_fields), 'utf8').digest('hex'),
        } });
    }
    for (const status of [307, 308]) {
      await t.test(`${status} retains one exact POST redirect chain`, async () => {
        const response = await submit(String(status));
        assert.equal(response.error, undefined);
        const writes = hits.filter(hit => hit.path === `/write-${status}`);
        assert.equal(writes.length, 2);
        assert.ok(writes.every(hit => hit.method === 'POST'));
        assert.equal(writes[0].body, writes[1].body);
      });
    }
    await t.test('303 changes to an independently admitted GET', async () => {
      const response = await submit('read');
      assert.equal(response.error, undefined);
      assert.equal(hits.filter(hit => hit.path === '/write-read').length, 1);
      const reads = hits.filter(hit => hit.path === '/read-finish');
      assert.equal(reads.length, 1);
      assert.equal(reads[0].method, 'GET');
    });
    await t.test('307 cannot expand the exact approved write target', async () => {
      await submit('changed');
      assert.equal(hits.filter(hit => hit.path === '/write-changed').length, 1);
      assert.equal(hits.filter(hit => hit.path === '/unapproved-write').length, 0);
      assert.ok(client.messages.some(message => message.event === 'navigationBlocked' &&
        message.reason === 'browser_submit_target_changed'));
    });
    await t.test('303 cannot bypass read redirect host admission', async () => {
      await submit('denied');
      assert.equal(hits.filter(hit => hit.path === '/write-denied').length, 1);
      assert.equal(hits.filter(hit => hit.path === '/denied-read').length, 0);
      assert.ok(client.messages.some(message => message.event === 'navigationBlocked' &&
        message.reason === 'fixture_host_denied'));
    });
    await t.test('308 cannot forward POST bytes to another admitted origin', async () => {
      await submit('cross');
      assert.equal(hits.filter(hit => hit.path === '/write-cross').length, 1);
      assert.equal(hits.filter(hit => hit.path === '/unapproved-cross').length, 0);
    });
    await client.close();
  });

// Execute the owning production functions unchanged with deterministic CDP
// events. The endpoint fixtures above separately qualify real Chromium.
const driverSource = await readFile(driverPath, 'utf8');
function productionFunction(start, end) {
  const begin = driverSource.indexOf(start);
  assert.notEqual(begin, -1);
  const finish = driverSource.indexOf(end, begin);
  assert.notEqual(finish, -1);
  return driverSource.slice(begin, finish);
}
function policyRuntime(overrides = {}) {
  const state = {
    URL, setTimeout, clearTimeout, closing: false, browserSession: undefined,
    primaryMainFrameId: 'main', primaryDocumentUrl: 'https://approved.invalid/',
    primaryFrameIds: new Set(['main']),
    primaryDocumentEpoch: 3, primaryNavigationEpoch: 4, primaryDocumentLoaderId:'loader-current',
    page: new EventEmitter(), pageSession: new EventEmitter(),
    documentRequests: new Map([['network-owner', {frameId:'main', loaderId:'loader-owner'}]]),
    NAVIGATION_TIMEOUT_MS: 25, ...overrides,
  };
  state.tabState = () => state;
  state.tabs = {activeId:'tab', settle:async()=>{}, pendingDialog:()=>undefined};
  state.tabOwners = new Map([['tab', state]]);
  state.tabExecution = {run:(_state,work)=>work()};
  runInNewContext([
    productionFunction('function assertOpen(', 'function validCommand('),
    productionFunction('function isHttpProtocol(', 'async function navigate('),
    productionFunction('function frameTreeIds(', 'function namespaceNode('),
    productionFunction('function navigationOwner(', 'async function guardRequest('),
    productionFunction('function waitForBlockedPrimaryNavigation(', 'function isSubmitRedirect('),
  ].join('\n'), state);
  return state;
}

test('empty child allowance rejects other schemes, top-level and stale tree authority', () => {
  const runtime = policyRuntime();
  const tree = {frame:{id:'main',url:runtime.primaryDocumentUrl,loaderId:'loader-current'},
    childFrames:[{frame:{id:'child',url:'about:blank'}}]};
  const owner = runtime.navigationOwner();
  const event = {frameId:'child',url:'about:blank'};
  assert.equal(runtime.isEmptyChildNavigation(event, tree, owner), true);
  for (const url of ['about:blank#fragment', 'about:blank?query',
    'data:text/html,synthetic', 'file:///tmp/synthetic', 'javascript:void(0)']) {
    assert.equal(runtime.isEmptyChildNavigation({...event,url},tree,owner),false,url);
  }
  for (const frameId of ['main','forged','detached']) {
    assert.equal(runtime.isEmptyChildNavigation({...event,frameId},tree,owner),false,frameId);
  }
  assert.equal(runtime.isEmptyChildNavigation({...event,url:'about:srcdoc'},tree,owner),true);
  // A queued local child can outlive the previous main document's loader.
  assert.equal(runtime.isEmptyChildNavigation(event,tree,{...owner,url:'about:blank',loaderId:'previous'}),true);
  assert.equal(runtime.isEmptyChildNavigation(event,{...tree,frame:{...tree.frame,id:'old-main'}},owner),false);
  runtime.primaryDocumentEpoch += 1;
  assert.equal(runtime.isCurrentNavigationOwner(owner),false);
});

test('late child tree lookup cannot stop a replacement main document', async () => {
  let release;
  const held = new Promise(resolve => { release = resolve; });
  let stops = 0;
  const runtime = policyRuntime({
    pageSession: {send: async method => {
      if (method === 'Page.getFrameTree') return held;
      if (method === 'Page.stopLoading') stops += 1;
    }},
    recordNavigationBlock: () => assert.fail('old document may not publish a block'),
    enqueueOutput: () => assert.fail('old document may not publish an event'),
  });
  const pending = runtime.blockDisallowedDocumentNavigation(
    {frameId:'detached',url:'about:blank'},runtime.navigationOwner());
  runtime.primaryNavigationEpoch += 1;
  release({frameTree:{frame:{id:'main',url:runtime.primaryDocumentUrl}}});
  await pending;
  assert.equal(stops,0);
});

test('denied main request joins exact error loader and stop, not an earlier stop', async () => {
  const runtime = policyRuntime();
  const event = {frameId:'main', networkId:'network-owner',
    request:{url:'https://approved.invalid/denied'}};
  let settled = false;
  const pending = runtime.waitForBlockedPrimaryNavigation(event).then(value => {settled = true; return value;});
  runtime.pageSession.emit('Page.frameStoppedLoading',{frameId:'main'});
  await Promise.resolve();
  assert.equal(settled,false);
  runtime.primaryDocumentEpoch += 1;
  runtime.pageSession.emit('Page.frameNavigated',{frame:{id:'main',loaderId:'loader-owner',
    url:'chrome-error://chromewebdata/',unreachableUrl:event.request.url}});
  await Promise.resolve();
  assert.equal(settled,false);
  runtime.pageSession.emit('Page.frameStoppedLoading',{frameId:'main'});
  assert.equal(await pending,true);
  assert.equal(runtime.pageSession.listenerCount('Page.frameNavigated'),0);
});

test('same URL foreign loader and late owned commit cannot grant settlement', async () => {
  const runtime = policyRuntime();
  const event = {frameId:'main',networkId:'network-owner',
    request:{url:'https://approved.invalid/denied'}};
  const pending = runtime.waitForBlockedPrimaryNavigation(event);
  runtime.primaryDocumentEpoch += 1;
  runtime.pageSession.emit('Page.frameNavigated',{frame:{id:'main',loaderId:'loader-foreign',
    unreachableUrl:event.request.url}});
  runtime.pageSession.emit('Page.frameStoppedLoading',{frameId:'main'});
  assert.equal(await pending,false);
  assert.equal(runtime.pageSession.listenerCount('Page.frameNavigated'),0);
  runtime.pageSession.emit('Page.frameNavigated',{frame:{id:'main',loaderId:'loader-owner',
    unreachableUrl:event.request.url}});
  runtime.pageSession.emit('Page.frameStoppedLoading',{frameId:'main'});
  assert.equal(runtime.pageSession.listenerCount('Page.frameStoppedLoading'),0);
});

for (const terminal of ['close']) {
  test(`actual ${terminal} settles the denied main owner`, async () => {
    const runtime = policyRuntime();
    const pending = runtime.waitForBlockedPrimaryNavigation({frameId:'main',networkId:'network-owner',
      request:{url:'https://approved.invalid/denied'}});
    if (terminal === 'close') runtime.page.emit('close');
    else runtime.pageSession.emit('Page.frameDetached',{frameId:'main'});
    assert.equal(await pending,true);
  });
}

test('held denied owner blocks queued action; expiry refuses reentry and late events', async () => {
  const sent = [];
  const diagnostics = [];
  let dispatched = 0;
  const runtime = policyRuntime({
    initialized: true, initializeAttempted: true, commandRunning: false,
    navigationSettlementFailed: false, blockedPrimaryNavigations: new Set(),
    queuedCommands: [{id:1,method:'navigate',params:{}},{id:2,method:'navigate',params:{}}],
    navigationFailure: reason => Object.assign(new Error(reason),{code:'browser_navigation_failed',reason}),
    emitDiagnostic: value => diagnostics.push(value),
    sendError: async (id,error) => sent.push({id,error}),
    sendResult: async (id,result) => sent.push({id,result}),
    navigate: async () => {
      dispatched += 1;
      runtime.blockedPrimaryNavigations.add(runtime.waitForBlockedPrimaryNavigation(event));
      return {};
    },
  });
  runInNewContext(productionFunction('async function settleBlockedPrimaryNavigations(', 'async function initialize('), runtime);
  const event = {frameId:'main',networkId:'network-owner',request:{url:'https://approved.invalid/denied'}};
  const drain = runtime.drainCommands();
  for (let i=0;i<8;i++) await Promise.resolve();
  assert.equal(dispatched,1);
  assert.equal(sent.length,0,'no reply or next action before actual settlement');
  await drain;
  assert.equal(dispatched,1,'expiry cannot admit queued action');
  assert.equal(sent.length,2);
  assert.ok(sent.every(receipt => receipt.error.reason === 'navigation_settlement_failed'));
  assert.deepEqual(diagnostics,['browser_navigation_settlement_failed']);
  runtime.primaryDocumentEpoch += 1;
  runtime.pageSession.emit('Page.frameNavigated',{frame:{id:'main',loaderId:'loader-owner',unreachableUrl:event.request.url}});
  runtime.pageSession.emit('Page.frameStoppedLoading',{frameId:'main'});
  await assert.rejects(runtime.executeCommand('navigate',{}),/navigation_settlement_failed/);
  assert.equal(dispatched,1);
});

test('detached main cannot settle from loader stop; only owner page close can settle', async () => {
  const runtime = policyRuntime();
  const event = {frameId:'main',networkId:'network-owner',request:{url:'https://approved.invalid/denied'}};
  let settled = false;
  const pending = runtime.waitForBlockedPrimaryNavigation(event).then(value => {settled = true; return value;});
  runtime.pageSession.emit('Page.frameDetached',{frameId:'main',reason:'swap'});
  runtime.primaryDocumentEpoch += 1;
  runtime.pageSession.emit('Page.frameNavigated',{frame:{id:'main',loaderId:'loader-owner',unreachableUrl:event.request.url}});
  runtime.pageSession.emit('Page.frameStoppedLoading',{frameId:'main'});
  await Promise.resolve();
  assert.equal(settled,false);
  runtime.page.emit('close');
  assert.equal(await pending,true);
});

test('detached main without owner page close expires unqualified', async () => {
  const runtime = policyRuntime();
  const pending = runtime.waitForBlockedPrimaryNavigation({frameId:'main',networkId:'network-owner',request:{url:'https://approved.invalid/denied'}});
  runtime.pageSession.emit('Page.frameDetached',{frameId:'main',reason:'remove'});
  assert.equal(await pending,false);
});

test('request evidence must be the owned Document and frame, with immutable loader', async () => {
  const runtime = policyRuntime({documentRequests:new Map()});
  const event = {frameId:'main',networkId:'network-owner',request:{url:'https://approved.invalid/denied'}};
  const pending = runtime.waitForBlockedPrimaryNavigation(event);
  for (const evidence of [
    {type:'Image',frameId:'main',requestId:'network-owner',loaderId:'loader-foreign'},
    {type:'Document',frameId:'foreign',requestId:'network-owner',loaderId:'loader-foreign'},
    {type:'Document',frameId:'main',requestId:'network-foreign',loaderId:'loader-foreign'},
  ]) runtime.pageSession.emit('Network.requestWillBeSent',evidence);
  runtime.pageSession.emit('Network.requestWillBeSent',{type:'Document',frameId:'main',requestId:'network-owner',loaderId:'loader-owner'});
  runtime.pageSession.emit('Network.requestWillBeSent',{type:'Document',frameId:'main',requestId:'network-owner',loaderId:'loader-foreign'});
  runtime.primaryDocumentEpoch += 1;
  runtime.pageSession.emit('Page.frameNavigated',{frame:{id:'main',loaderId:'loader-owner',unreachableUrl:event.request.url}});
  runtime.pageSession.emit('Page.frameStoppedLoading',{frameId:'main'});
  assert.equal(await pending,true);
});

test('background denial joins before first queued command dispatch', async () => {
  const sent = [];
  let dispatched = 0;
  const runtime = policyRuntime({
    initialized:true, initializeAttempted:true, commandRunning:false,
    navigationSettlementFailed:false, blockedPrimaryNavigations:new Set(),
    queuedCommands:[{id:1,method:'navigate',params:{}}],
    navigationFailure:reason => Object.assign(new Error(reason),{reason}),
    emitDiagnostic:() => {}, sendError:async(id,error) => sent.push({id,error}),
    sendResult:async(id,result) => sent.push({id,result}),
    navigate:async() => {dispatched += 1; return {};},
  });
  runInNewContext(productionFunction('async function settleBlockedPrimaryNavigations(', 'async function initialize('),runtime);
  const event={frameId:'main',networkId:'network-owner',request:{url:'https://approved.invalid/denied'}};
  runtime.blockedPrimaryNavigations.add(runtime.waitForBlockedPrimaryNavigation(event));
  const drain=runtime.drainCommands();
  await Promise.resolve();
  assert.equal(dispatched,0,'pre-existing owner fences even the first command');
  assert.equal(sent.length,0);
  runtime.primaryDocumentEpoch += 1;
  runtime.pageSession.emit('Page.frameNavigated',{frame:{id:'main',loaderId:'loader-owner',unreachableUrl:event.request.url}});
  await Promise.resolve();
  assert.equal(dispatched,0,'error commit alone does not settle load');
  runtime.pageSession.emit('Page.frameStoppedLoading',{frameId:'main'});
  await drain;
  assert.equal(dispatched,1);
  assert.equal(sent.length,1);
  assert.equal(sent[0].error,undefined);
});

test('already expired background denial refuses first queued executor immediately', async () => {
  let dispatched=0;
  const sent=[];
  const runtime=policyRuntime({
    initialized:true, initializeAttempted:true, commandRunning:false,
    navigationSettlementFailed:false, blockedPrimaryNavigations:new Set(),
    queuedCommands:[{id:1,method:'navigate',params:{}}],
    navigationFailure:reason => Object.assign(new Error(reason),{reason}),
    emitDiagnostic:() => {}, sendError:async(id,error) => sent.push({id,error}),
    sendResult:async() => assert.fail('unsettled owner cannot return success'),
    navigate:async() => {dispatched += 1; return {};},
  });
  runInNewContext(productionFunction('async function settleBlockedPrimaryNavigations(', 'async function initialize('),runtime);
  const pending=runtime.waitForBlockedPrimaryNavigation({frameId:'main',networkId:'network-owner',request:{url:'https://approved.invalid/denied'}});
  runtime.blockedPrimaryNavigations.add(pending);
  assert.equal(await pending,false);
  await runtime.drainCommands();
  assert.equal(dispatched,0);
  assert.equal(sent[0].error.reason,'navigation_settlement_failed');
});
