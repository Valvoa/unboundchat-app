import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { readFile, writeFile, cp, rm, symlink } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { AsyncLocalStorage } from 'node:async_hooks';
import { EventEmitter } from 'node:events';
import vm from 'node:vm';
import { test } from 'node:test';
import { BrowserTabs } from '../tabs.mjs';
import { DriverClient, NATIVE_TEST_TIMEOUT_MS, driverPath, createBrowserFixtureDirectory } from './support.mjs';

async function fixture(t, delayedAdmission = false) {
  const hits = [];
  const server = createServer((request, response) => {
    hits.push(request.url);
    response.setHeader('Content-Type', 'text/html');
    if (request.url === '/download') {
      response.setHeader('Content-Disposition','attachment; filename="child.txt"');
      response.end('original child bytes'); return;
    }
    if (request.url === '/private-redirect') {
      response.writeHead(302, {location: 'http://private.test/secret'}); response.end(); return;
    }
    response.end(request.url === '/child' ? `<title>Child</title>
      <button onclick="document.title=confirm('Child confirm')?'accepted':'declined'">Confirm child</button>
      <a href="/download" download>Download child</a>
      <script>if(opener)opener.postMessage('child-ready','*')</script>` :
      `<title>Parent</title><button onclick="window.open('/child')">Script popup</button>
      <a href="/child" target="_blank">Blank popup</a>
      <a href="/private-redirect" target="_blank">Private redirect</a>
      <script>addEventListener('message',e=>{if(e.data==='child-ready')document.title='Message received'})</script>`);
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const base = `http://127.0.0.1:${server.address().port}`;
  let driver=driverPath;
  if(delayedAdmission) {
    const root=await createBrowserFixtureDirectory('delayed-popup-');
    t.after(()=>rm(root,{recursive:true,force:true}));
    for(const name of ['driver.mjs','tabs.mjs','native_actions.mjs','upload_transport.mjs','download_streams.mjs','chromium.sh'])await cp(join(dirname(driverPath),name),join(root,name));
    await symlink(join(dirname(driverPath),'node_modules'),join(root,'node_modules'));
    const source=await readFile(join(root,'tabs.mjs'),'utf8');
    const marker="options.context.on('page', page => tabs.#track(tabs.#admit(page)));";
    assert.ok(source.includes(marker));
    if(delayedAdmission==='denied' || delayedAdmission==='close-failed') {
      // A failed first navigation can disappear from Playwright's page list
      // while its original Chromium target remains live.
      await writeFile(join(root,'tabs.mjs'),source.replace(marker,"options.context.on('page', page => { void page; });"));
      const native=await readFile(join(root,'driver.mjs'),'utf8');
      await writeFile(join(root,'driver.mjs'),native.replace("case 'console': return consoleOutput(params);","case 'console': return (await browserSession.send('Target.getTargets')).targetInfos.filter(target => target.type==='page');"));
      if(delayedAdmission==='close-failed') {
        const closing="browserSession.send('Target.closeTarget',{targetId:popup.targetId})";
        assert.ok(native.includes(closing));
        await writeFile(join(root,'driver.mjs'),native.replace(closing,'Promise.resolve({success:false})'));
      }
    } else {
      const delay=delayedAdmission===true?700:delayedAdmission;
      await writeFile(join(root,'tabs.mjs'),source.replace(marker,`options.context.on('page', page => setTimeout(() => tabs.#track(tabs.#admit(page)), ${delay}));`));
    }
    driver=join(root,'driver.mjs');
  }
  const client = new DriverClient({driver,authorize: event => ({allow: new URL(event.url).origin === base, reason:'blocked_url_host'})});
  t.after(async () => {
    if (client.child.exitCode === null) await client.close();
    server.closeAllConnections(); await new Promise(resolve => server.close(resolve));
  });
  await client.start({executable:process.env.UNBOUND_TEST_CHROMIUM,agentName:'__ubcAx_tab_driver'});
  await client.command('navigate',{url:base});
  return {client,base,hits};
}
test('script popup receipt waits for the native target before delayed page admission', {timeout:NATIVE_TEST_TIMEOUT_MS},async t=>{
  const {client}=await fixture(t,true);
  const action=await click(client,await snapshot(client),'Script popup');
  assert.equal(action.new_tab_ids.length,1);
  const next=await click(client,await snapshot(client),'Script popup');
  assert.equal(next.new_tab_ids.length,1);
  assert.notEqual(next.new_tab_ids[0],action.new_tab_ids[0]);
  const stale=(await client.command('axAct',{doc:'retired',ref:'e1',action:'click'})).result;
  assert.deepEqual(stale.new_tab_ids,[]);
});
test('late popup admission stays unknown and cannot enter a later action receipt', {timeout:NATIVE_TEST_TIMEOUT_MS},async t=>{
  const {client}=await fixture(t,3500);
  const action=await click(client,await snapshot(client),'Script popup');
  assert.equal(action.code,'TIMEOUT');
  assert.equal(action.ok,false);
  assert.deepEqual(action.new_tab_ids,[]);
  await new Promise(resolve=>setTimeout(resolve,1200));
  const listed=(await client.command('tabsList',{})).result;
  assert.equal(listed.tabs.length,2);
  const stale=(await client.command('axAct',{doc:'retired',ref:'e1',action:'click'})).result;
  assert.deepEqual(stale.new_tab_ids,[]);
});
test('denied unadmitted popup retires its actual target instead of hiding a native orphan', {timeout:NATIVE_TEST_TIMEOUT_MS},async t=>{
  const {client,base}=await fixture(t,'denied');
  const action=await click(client,await snapshot(client),'Private redirect');
  assert.equal(action.code,'TIMEOUT');
  const targets=(await client.command('console',{})).result;
  assert.equal(targets.length,1,'the native target must retire, not just vanish from tabsList');
  assert.equal(targets[0].url,base+'/');
  assert.equal((await snapshot(client)).title,'Parent');
});
test('failed denied-popup close reports unknown once and Stop clears native debt', {timeout:NATIVE_TEST_TIMEOUT_MS},async t=>{
  const {client}=await fixture(t,'close-failed');
  const snap=await snapshot(client);
  const ref=snap.nodes.find(n=>n.name==='Private redirect' && n.actionable).ref;
  const action=await client.command('axAct',{doc:snap.doc,ref,action:'click'});
  assert.equal(action.result?.code,'TIMEOUT',JSON.stringify(action));
  assert.equal(action.result.detail,'tab_cleanup_pending');
  for(let i=0;i<3;i++) {
    const before=performance.now();
    const blocked=await client.command('axSnapshot',{});
    assert.equal(blocked.error?.code,'tab_cleanup_pending');
    assert.ok(performance.now()-before<1000,'retained debt must not start another native close wait');
  }
  await client.close();
  assert.equal(client.stderr.split('browser_tab_cleanup_pending').length-1,1);
  assert.equal(client.nativeOwner.cleaned,true,'Stop joins kernel emptiness before deleting native ownership');
});
async function snapshot(client) {
  const reply = await client.command('axSnapshot',{});
  assert.ok(reply.result, JSON.stringify(reply)); return reply.result;
}
async function click(client, snap, name) {
  const ref = snap.nodes.find(node => node.name === name && node.actionable)?.ref;
  assert.ok(ref, name);
  const reply = await client.command('axAct',{doc:snap.doc,ref,action:'click'});
  assert.ok(reply.result,JSON.stringify(reply)); return reply.result;
}
for (const name of ['Script popup','Blank popup']) {
  test(`${name} reports child and keeps opener, first-tab lifetime and stale refs`, {timeout:NATIVE_TEST_TIMEOUT_MS},async t => {
    const {client,base,hits} = await fixture(t);
    const parent = await snapshot(client);
    const before = (await client.command('tabsList',{})).result;
    const action = await click(client,parent,name);
    assert.equal(action.new_tab_ids.length,1);
    const childId = action.new_tab_ids[0];
    const tabs = (await client.command('tabsList',{})).result;
    assert.equal(tabs.active_tab_id,before.active_tab_id);
    assert.equal(tabs.tabs.length,2);
    assert.equal((await snapshot(client)).url,base+'/');
    if(name==='Script popup') assert.equal((await snapshot(client)).title,'Message received');
    await client.command('tabsSwitch',{tab_id:childId});
    assert.equal((await snapshot(client)).title,'Child','child is prepared on its existing document');
    const stale = await client.command('axAct',{doc:parent.doc,ref:parent.nodes.find(n=>n.name===name && n.actionable).ref,action:'click'});
    assert.notEqual(stale.result?.code,'OK');
    await client.command('tabsClose',{tab_id:before.active_tab_id});
    assert.equal((await snapshot(client)).title,'Child','closing page one does not retire the group');
    const opened = (await client.command('tabsOpen',{url:base+'/',activate:false})).result;
    assert.equal(opened.tabs.length,2,'root API still opens siblings');
    assert.equal(hits.filter(path=>path==='/child').length,1,'popup is never replayed');
  });
}
test('popup redirects are guarded before their request and parent survives', {timeout:NATIVE_TEST_TIMEOUT_MS},async t => {
  const {client,base,hits}=await fixture(t);
  const result = await click(client,await snapshot(client),'Private redirect');
  assert.equal(result.new_tab_ids.length,1);
  assert.equal((await snapshot(client)).url,base+'/');
  assert.equal(hits.filter(path=>path==='/private-redirect').length,1);
  assert.ok(client.messages.some(message=>message.event==='navigationBlocked' && message.reason==='blocked_url_host'));
});
test('background confirm needs exact tab/page/dialog; navigation is refused', {timeout:NATIVE_TEST_TIMEOUT_MS},async t=>{
  const {client,base}=await fixture(t);
  const parentId=(await client.command('tabsList',{})).result.active_tab_id;
  const opened=(await client.command('tabsOpen',{url:base+'/child'})).result;
  const childId=opened.active_tab_id;
  assert.equal((await click(client,await snapshot(client),'Confirm child')).code,'NEEDS_USER');
  const pending=(await client.command('dialogState',{})).result;
  const navigate=await client.command('navigate',{url:base});
  assert.equal(navigate.error.code,'dialog_pending');
  await client.command('tabsSwitch',{tab_id:parentId});
  assert.equal((await snapshot(client)).title,'Parent');
  const wrong=await client.command('answerDialog',{accept:true,tab_id:parentId,page_id:pending.page_id,dialog_id:pending.dialog_id});
  assert.ok(wrong.error);
  const stalePage=await client.command('answerDialog',{accept:true,tab_id:childId,page_id:'wrong-page',dialog_id:pending.dialog_id});
  assert.equal(stalePage.error?.code,'tab_stale_dialog');
  assert.equal((await client.command('dialogState',{tab_id:childId})).result.pending,true);
  const answer=await client.command('answerDialog',{accept:false,tab_id:childId,page_id:pending.page_id,dialog_id:pending.dialog_id});
  assert.equal(answer.result.answered,true);
  await client.command('tabsSwitch',{tab_id:childId});
  assert.equal((await snapshot(client)).title,'declined');
});

test('user gesture during takeover selects the popup and publishes its live page', {timeout:NATIVE_TEST_TIMEOUT_MS},async t=>{
  const {client,base}=await fixture(t);
  const parent=(await client.command('tabsList',{})).result.active_tab_id;
  await client.command('live_attach',{});
  await client.command('takeover_start',{});
  // The first control is a real native gesture, not an agent axAct call.
  const result=(await client.command('user_click',{x:50,y:18})).result;
  assert.equal(result.new_tab_ids.length,1);
  assert.notEqual(result.active_tab_id,parent);
  assert.equal(result.active_tab_id,result.new_tab_ids[0]);
  assert.equal((await snapshot(client)).title,'Child');
  assert.ok(client.messages.some(message=>message.event==='live_navigated' && message.url===base+'/child'));
  await client.command('takeover_end',{});
});

const driver=await readFile(new URL('../driver.mjs',import.meta.url),'utf8');
test('child download keeps source ownership after switching and closing its tab', {timeout:NATIVE_TEST_TIMEOUT_MS},async t=>{
  const {client,base}=await fixture(t);
  const parentId=(await client.command('tabsList',{})).result.active_tab_id;
  const childId=(await client.command('tabsOpen',{url:base+'/child'})).result.active_tab_id;
  await click(client,await snapshot(client),'Download child');
  let files=[];
  for(let i=0;i<20 && files.length===0;i++) {
    const reply=await client.command('take_downloads',{});
    assert.ok(reply.result,JSON.stringify(reply)); files=reply.result;
    if(!files.length) await new Promise(resolve=>setTimeout(resolve,50));
  }
  assert.equal(files.length,1); assert.equal(files[0].tab_id,childId);
  await client.command('tabsSwitch',{tab_id:parentId});
  await client.command('tabsClose',{tab_id:childId});
  assert.equal((await readFile(files[0].path,'utf8')),'original child bytes');
  const refused=await client.command('ack_download',{path:files[0].path+'-other'});
  assert.ok(refused.error);
  assert.equal((await client.command('ack_download',{path:files[0].path})).result.removed,true);
});
function section(start,end){return driver.slice(driver.indexOf(start),driver.indexOf(end,driver.indexOf(start)));}
test('stale live_navigated is dropped after an A-B-A round trip', async t => {
  const context = new EventEmitter();
  context.pages = () => [];
  context.newCDPSession = async () => Object.assign(new EventEmitter(), { send: async () => {} });
  context.newPage = async () => {
    const page = Object.assign(new EventEmitter(), { url: () => 'about:blank', opener: async () => null });
    page.mainFrame = () => page;
    page.close = async () => page.emit('close');
    context.emit('page', page);
    return page;
  };
  const tabs = await BrowserTabs.create({ context, runId: 7, sessionId: 'live-7', installGuards: async () => {} });
  t.after(() => tabs.closeAll());
  const parent = await tabs.open();
  const child = await tabs.open({ activate: false });
  const page = tabs.pageFor(parent.id);
  let resume;
  const loaded = new Promise(resolve => { resume = resolve; });
  page.waitForLoadState = () => loaded;
  const state = { page, consoleMessages: [], jsErrors: [] };
  const emitted = [];
  const pending = [];
  const sandbox = { state, id: parent.id, tabs, liveAttached: true, closing: false,
    NAVIGATION_TIMEOUT_MS: 15000, tabState: () => state,
    onPage: (event, callback) => page.on(event, callback),
    trackBackground: task => pending.push(task),
    navigationMetadata: async () => ({ url: 'https://public.example/', title: 'Current page' }),
    enqueueOutput: async event => emitted.push(event) };
  vm.createContext(sandbox);
  vm.runInContext(section("    onPage('framenavigated',", '    tabState().pageSession ='), sandbox);
  page.emit('framenavigated', page);
  assert.equal(pending.length, 1, 'navigation is waiting for the load');
  tabs.switchTo(child.id);
  tabs.switchTo(parent.id);
  resume();
  await Promise.all(pending);
  assert.equal(emitted.length, 0, 'the old selection must not publish a live page');
  page.emit('framenavigated', page);
  await Promise.all(pending);
  assert.equal(emitted.length, 1, 'a fresh navigation still publishes');
  assert.equal(emitted[0].event, 'live_navigated');
});
test('Lane 2 read deadline fences late CDP work before send',async()=>{
  let resume;let sends=0;
  const gate=new Promise(resolve=>{resume=resolve});
  const sandbox={AsyncLocalStorage,setTimeout,clearTimeout,Date,
    DriverError:class extends Error{},tabState:()=>({pageSession:{send:async()=>{sends++;return {}}}})};
  vm.createContext(sandbox);
  vm.runInContext(section('const pageReadOwner =','async function settleBlockedPrimaryNavigations'),sandbox);
  let late;
  sandbox.work=()=>{late=gate.then(()=>sandbox.pageCdpCall('Page.getFrameTree',{}));return late;};
  await assert.rejects(sandbox.runPageRead(sandbox.work,5));
  resume(); await assert.rejects(late); assert.equal(sends,0);
});
test('Lane 2 thrown action cannot turn an unspent submit into success',async()=>{
  const state={id:'tab',frameDocs:new Map([['','doc']]),references:new Map([['e1',{}]]),
    page:{url:()=> 'https://example.com/after'},pageSession:{send:async()=>{throw new Error('fake CDP input failed')}},
    primaryDocumentEpoch:1,dialogWaiters:new Set(),navigationBlockSequence:0};
  const sandbox={setTimeout,clearTimeout,Promise,Date,JSON,Buffer,NAVIGATION_TIMEOUT_MS:1000,
    DriverError:class extends Error{},TabError:class extends Error{},HTTP_URL:/^https?:\/\//,
    tabState:()=>state,popupSubmitClaims:new Map(),tabs:{requireReference(){},mintPermit(){return {}},pendingDialog(){return undefined}},
    hasOnlyKeys:()=>true,frameForRef:async()=>({frameId:'main',prefix:'',localRef:'e1'}),
    isolatedAgentCall:async()=>({}),waitForPossibleNavigation:()=>({result:Promise.resolve({type:'navigated'}),dispose(){}}),
    navigationBlockAfter:()=>undefined,waitForNavigationStability:async()=>true,
    boundedInputPageCall:async task=>task,
    nativeAction:async config=>{config.onInputDelivered();await config.send('Input.dispatchMouseEvent',{});},
    sendNativeInput:async(session,method,args)=>session.send(method,args)};
  vm.createContext(sandbox);vm.runInContext(section('async function axAct(params)', 'async function axClassify'),sandbox);
  await assert.rejects(sandbox.axAct({doc:'doc',ref:'e1',action:'click',approvedSubmit:{
    url:'https://example.com/submit',method:'post',enctype:'application/x-www-form-urlencoded',digest:'a'.repeat(64)}}),
    /browser_submit_payload_unverifiable/);
});

test('non-interactive page dialogs are dismissed and never wedge navigation', {timeout:NATIVE_TEST_TIMEOUT_MS}, async t => {
  const server=createServer((request,response)=>{
    response.setHeader('Content-Type','text/html');
    response.end(request.url==='/dialog' ? `<title>Before</title><script>alert('notice');document.title=confirm('confirm')?'accepted':'dismissed'</script>` : '<title>Next</title>');
  });
  await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve));
  const base=`http://127.0.0.1:${server.address().port}`;
  const client=new DriverClient({authorize:()=>({allow:true})});
  t.after(async()=>{await client.close();server.closeAllConnections();await new Promise(resolve=>server.close(resolve));});
  await client.start({executable:process.env.UNBOUND_TEST_CHROMIUM});
  const first=await client.command('navigate',{url:base+'/dialog'});
  assert.ok(first.result,JSON.stringify(first));
  assert.equal(first.result.title,'dismissed');
  assert.equal((await client.command('dialogState',{})).result.pending,false);
  assert.equal((await client.command('navigate',{url:base+'/next'})).result.title,'Next');
});


test('request guard refuses traffic while exact tab group Stop is pending', async()=>{
  const sends=[];
  const sandbox={interactiveMode:true,closing:false,stoppingTabs:()=>true,
    tabExecution:{getStore:()=>undefined},
    cachedRequestAuthorization:async()=>({allow:true}),
    browserSession:{send:async(method,args)=>sends.push([method,args])},
    validSafeToken:()=>false};
  vm.createContext(sandbox);
  vm.runInContext(section('async function guardRequest(', 'function waitForBlockedPrimaryNavigation'),sandbox);
  await sandbox.guardRequest({requestId:'owned',frameId:'background',resourceType:'Image',request:{url:'https://public.example/image',method:'GET'}});
  assert.equal(sends.length,1);
  assert.equal(sends[0][0],'Fetch.failRequest');
});

test('background request uses its own physical tab while another tab is active',async()=>{
  const parent={id:'parent',primaryFrameIds:new Set(['parent-frame'])};
  const child={id:'child',primaryFrameIds:new Set(['child-frame'])};
  const storage=new AsyncLocalStorage();
  const sends=[];
  const sandbox={tabOwners:new Map([['parent',parent],['child',child]]),tabs:{activeId:'parent'},
    tabExecution:storage,popupSubmitClaims:new Map(),networkTasks:new Set(),
    browserSession:{send:async(method,args)=>sends.push([method,args,storage.getStore()?.id])},
    guardRequest:async event=>sandbox.browserSession.send('Fetch.continueRequest',{requestId:event.requestId})};
  vm.createContext(sandbox);
  vm.runInContext(section('async function onRequestPaused(', 'function navigationOwner()'),sandbox);
  await sandbox.onRequestPaused({requestId:'background-get',resourceType:'Image',frameId:'child-frame'});
  await Promise.all([...sandbox.networkTasks]);
  assert.equal(sends.length,1);
  assert.deepEqual(sends[0],['Fetch.continueRequest',{requestId:'background-get'},'child']);
});

test('native close during page preparation retires its provisional frame owner',async()=>{
  const page=new EventEmitter();
  let reject;
  const pending=new Promise((resolve,fail)=>{reject=fail;});
  const storage=new AsyncLocalStorage();
  const sandbox={tabOwners:new Map(),nativeTabOwners:new Map(),tabExecution:storage,
    tabState:()=>storage.getStore(),
    context:{newCDPSession:async()=>({send:()=>pending})}};
  vm.createContext(sandbox);
  vm.runInContext(section('async function prepareTab(', 'let browser;'),sandbox);
  const preparing=sandbox.prepareTab(page,'provisional',{});
  await new Promise(resolve=>setImmediate(resolve));
  page.emit('close');
  reject(new Error('original session closed'));
  await assert.rejects(preparing,/original session closed/);
  assert.equal(sandbox.tabOwners.size,0);
  assert.equal(sandbox.nativeTabOwners.size,0);
});
