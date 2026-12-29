import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { test } from 'node:test';
import vm from 'node:vm';
import { DriverClient, loadPageAgent } from './support.mjs';

const driver = await readFile(new URL('../driver.mjs', import.meta.url), 'utf8');
function driverFunction(name) {
  const match = driver.match(new RegExp(`^(?:async )?function ${name}\\([^]*?^}`, 'm'));
  assert.ok(match, name);
  return match[0];
}
const playwright = await import(process.env.UNBOUND_TEST_PLAYWRIGHT || '../node_modules/playwright-core/index.mjs');
async function fixture(t, html) {
  const server = createServer((req, res) => {
    if (req.url === '/pending') return; // Intentionally never completes.
    res.setHeader('Content-Type', 'text/html'); res.end(html);
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  t.after(() => { server.closeAllConnections(); server.close(); });
  const browser = await playwright.chromium.launch({
    executablePath: process.env.UNBOUND_TEST_CHROMIUM || '/snap/bin/chromium',
    headless: true,
  });
  t.after(async () => {
    await browser.close(); server.closeAllConnections();
    await new Promise(resolve => server.close(resolve));
  });
  const page = await browser.newPage();
  // Refuse all non-fixture requests, including accidental fixture edits.
  const url = `http://127.0.0.1:${server.address().port}`;
  await page.route('**/*', route => route.request().url().startsWith(url + '/') ? route.continue() : route.abort());
  await page.addInitScript(await loadPageAgent('agent'));
  return {page, url};
}

test('comment nodes in text, controls, tables, slots and shadows retain full extraction', async t => {
  const {page,url} = await fixture(t, `<!doctype html><!--before--><html><!--root--><body><!--first-->
    <h1><!--start-->Heading<!--end--></h1><p>Before<!--middle--><span> inside<!--nested--> after</span><!--tail--></p>
    <a href="/next"><!--link-->Linked text</a><button><!--button-->Button text</button>
    <table><tr><th><!--header-->Column</th></tr><tr><td>Cell<!--cell--> value</td></tr></table>
    <div id="shadow"></div><div id="slotted"><span><!--slot-->Slotted text</span></div>
    <p>Last fact<!--last--></p><!--body--></body><!--after--></html>`);
  await page.goto(url);
  await page.evaluate(() => {
    document.querySelector('#shadow').attachShadow({mode:'open'}).innerHTML='<p><!--shadow-->Shadow text</p>';
    document.querySelector('#slotted').attachShadow({mode:'open'}).innerHTML='<!--slot before--><slot></slot><!--slot after-->';
  });
  for (const max_chars of [20000,100000]) {
    const result = await page.evaluate(input => window.agent.extract(input), {max_chars});
    for (const text of ['Heading','Before inside after','Linked text','Column','Cell value','Shadow text','Slotted text','Last fact']) assert.ok(result.text.includes(text), text);
    assert.equal(result.truncated, false);
  }
  assert.ok((await page.evaluate(() => window.agent.query({role:'button',name:'Button text'}))).matches.length);
  assert.ok((await page.evaluate(() => window.agent.search({text:'Last fact'}))).matches.length);
});

test('linked descendant image alt contributes its accessible name', async t => {
  const {page,url} = await fixture(t, `<a href="/next"><span><img alt="Weather map"></span></a>
    <a href="/next" aria-label="Explicit">Text<img alt="Ignored"></a>
    <a href="/next">View <span><img alt="forecast"></span> now</a>`);
  await page.goto(url);
  const names = await page.evaluate(() => window.agent.snapshot().nodes.filter(n=>n.role==='link').map(n=>n.name));
  assert.deepEqual(names,['Weather map','Explicit','View forecast now']);
});

test('blank and srcdoc child documents do not block parent navigation or reads', async t => {
  const {page,url} = await fixture(t, '<h1>Parent fact</h1><iframe></iframe><iframe srcdoc="<p>Child fact</p>"></iframe>');
  await page.goto(url);
  const tree = {frame:{id:'main',url,loaderId:'new'},childFrames:[{frame:{id:'child',url:'about:blank'}}]};
  const owner = {frameId:'main',url,loaderId:'old'};
  const context = vm.createContext({isHttpProtocol:v=>/^https?:/.test(v),frameTreeIds:tree=>[tree.frame.id,...tree.childFrames.map(f=>f.frame.id)]});
  vm.runInContext(driverFunction('isEmptyChildNavigation'),context);
  for (const childUrl of ['about:blank','about:srcdoc']) {
    assert.equal(context.isEmptyChildNavigation({url:childUrl,frameId:'child'},tree,owner),true);
    assert.equal(context.isEmptyChildNavigation({url:childUrl,frameId:'main'},tree,owner),false);
  }
  for (const childUrl of ['data:text/html,x','file:///tmp/x','about:config','about:blank?x']) assert.equal(context.isEmptyChildNavigation({url:childUrl,frameId:'child'},tree,owner),false);
  const extracted = await page.evaluate(() => window.agent.extract());
  assert.match(extracted.text,/Parent fact/); assert.match(extracted.text,/Child fact/);
});

test('usable document navigates despite never-ending resources and reports incomplete reads', {timeout:20000}, async t => {
  const {page,url} = await fixture(t, '<h1>Usable fact</h1><img src="/pending">');
  const state = {page,primaryNavigationEpoch:0,navigationBlockSequence:0};
  const context = vm.createContext({tabState:()=>state,requireNoDialog(){},assertOpen(){},
    hasOnlyKeys:()=>true,validateHttpUrl:v=>v,NAVIGATION_TIMEOUT_MS:1500,requireCurrentRead(){},runPageRead:work=>work(),
    mapNavigationError:e=>e,navigationBlockAfter:()=>null,navigationMetadata:()=>({url:page.url()}),
    waitForNavigationStability:async()=>true});
  vm.runInContext(driverFunction('navigate'),context);
  await context.navigate({url});
  assert.equal(await page.evaluate(()=>document.readyState),'interactive');
  const extracted = await page.evaluate(() => window.agent.extract());
  assert.match(extracted.text,/Usable fact/); assert.equal(extracted.incomplete,true);
  const snapshot=await page.evaluate(()=>window.agent.snapshot());
  assert.equal(snapshot.incomplete,true); assert.equal(snapshot.truncated,true);
});

test('top-level local and non-HTTP schemes remain refused', () => {
  const context = vm.createContext({invalidRequest:()=>new Error('invalid'),HTTP_URL:/^https?:\/\//i});
  context.URL = URL;
  vm.runInContext(driverFunction('validateHttpUrl'),context);
  for (const url of ['about:blank','about:srcdoc','data:text/html,x','file:///tmp/x','javascript:void(0)','ftp://example.com/']) assert.throws(()=>context.validateHttpUrl(url));
});


test('native helper reads local frames and a usable page with hanging resources', {timeout:30000}, async t => {
  const {url} = await fixture(t, '<h1>Parent usable</h1><iframe></iframe><iframe srcdoc="<p>Child readable</p>"></iframe><img src="/pending">');
  const client = new DriverClient({authorize:event=>({allow:event.url.startsWith(url + '/'),reason:'blocked_url_host'})});
  t.after(()=>client.close());
  await client.start({executable:process.env.UNBOUND_TEST_CHROMIUM,agentName:'__ubcAx_benchmark'});
  const navigation = await client.command('navigate',{url});
  assert.equal(navigation.error,undefined);
  const read = await client.command('axExtract',{});
  assert.equal(read.error,undefined); assert.match(read.result.text,/Parent usable/);
  assert.equal(read.result.incomplete,true);
  const snapshot = await client.command('axSnapshot',{});
  assert.equal(snapshot.error,undefined); assert.match(snapshot.result.text,/Child readable/);
  assert.equal(client.messages.some(message=>message.event==='navigationBlocked'),false);
  for (const bad of ['about:blank','about:srcdoc','data:text/html,x','file:///tmp/x','ftp://example.com/']) {
    assert.equal((await client.command('navigate',{url:bad})).error.code,'browser_invalid_request');
  }
});

test('work budget returns every fact exactly once through bounded continuations', async t => {
  const factNumbers = Array.from({length:600}, (_, i) => i);
  // Each section costs 63 visits (section, 60 empty divs, paragraph and text),
  // exceeding 30,000 work units while staying below 3,000 output nodes and
  // 1,000 extraction blocks. Only the work ceiling should split this read.
  const {page,url} = await fixture(t, factNumbers.map(i =>
    `<section>${'<div></div>'.repeat(60)}<p>Fact number ${i}</p></section>`).join(''));
  await page.goto(url);
  let result = await page.evaluate(() => window.agent.extract({max_chars:100000}));
  assert.equal(result.code, 'OK');
  assert.equal(result.incomplete, true);
  assert.equal(result.scanLimited, true);
  assert.equal(result.truncated, true);
  assert.ok(result.blocks.length > 0);
  assert.match(result.text, /Fact number 0\b/);
  assert.ok(result.continuation);
  const texts = [result.text];
  let rounds = 0;
  // About 37,800 visits require two scan chunks: exactly one continuation.
  // Bound the loop too, so a broken cursor cannot hang the regression test.
  while (result.continuation && rounds < 2) {
    result = await page.evaluate(continuation =>
      window.agent.extract({max_chars:100000,continuation}), result.continuation);
    assert.equal(result.code, 'OK');
    texts.push(result.text);
    rounds++;
  }
  assert.equal(rounds, 1);
  assert.equal(result.continuation, null);
  assert.equal(result.incomplete, false);
  assert.equal(result.scanLimited, false);
  assert.equal(result.truncated, false);
  const extracted = Array.from(texts.join('\n').matchAll(/Fact number (\d+)/g), match => Number(match[1]));
  assert.deepEqual(extracted, factNumbers);
});

test('slow clock alone does not limit a small page scan or change its text', async t => {
  const factNumbers = Array.from({length:300}, (_, i) => i);
  const {page,url} = await fixture(t, factNumbers.map(i => `<p>Fact number ${i}</p>`).join(''));
  await page.goto(url);
  const normal = await page.evaluate(() => window.agent.extract({max_chars:100000}));
  // The former regression clock advanced 25 ms per call to force a one-second
  // deadline. Elapsed time must no longer determine which facts are available.
  await page.evaluate(() => {
    let tick = performance.now();
    Object.defineProperty(performance, 'now', {value:() => tick += 25});
  });
  const slow = await page.evaluate(() => window.agent.extract({max_chars:100000}));
  for (const result of [normal, slow]) {
    assert.equal(result.code, 'OK');
    assert.equal(result.incomplete, false);
    assert.equal(result.scanLimited, false);
    assert.equal(result.truncated, false);
    assert.equal(result.continuation, null);
  }
  assert.equal(slow.text, normal.text);
  assert.deepEqual(Array.from(slow.text.matchAll(/Fact number (\d+)/g), match => Number(match[1])), factNumbers);
});

for(const matched of [true,false]) test(`submit receipt settles before final approval check, matched=${matched}`, async()=>{
  const state={frameDocs:new Map([['','doc']]),references:new Map([['e1',{}]]),
    page:{url:()=> 'https://example.com/before'},pageSession:{},primaryDocumentEpoch:1,
    dialogWaiters:new Set(),navigationBlockSequence:0};
  let dispatches=0;
  const context=vm.createContext({setTimeout,clearTimeout,Promise,Date,JSON,Buffer,
    NAVIGATION_TIMEOUT_MS:1000,DriverError:class extends Error{},TabError:class extends Error{},HTTP_URL:/^https?:\/\//,
    tabState:()=>state,popupSubmitClaims:new Map(),tabs:{requireReference(){},mintPermit(){return {}},pendingDialog(){}},
    hasOnlyKeys:()=>true,frameForRef:async()=>({frameId:'main',prefix:'',localRef:'e1'}),
    isolatedAgentCall:async()=>({}),navigationBlockAfter:()=>undefined,
    waitForNavigationStability:async()=>true,boundedInputPageCall:async task=>task,
    nativeAction:async()=>{dispatches++;return {code:'OK',ok:true};},
    waitForPossibleNavigation:()=>({result:new Promise(resolve=>setTimeout(()=>{
      if(state.approvedSubmit)state.approvedSubmit.matched=matched;
      resolve({type:'none'});
    },20)),dispose(){}})});
  vm.runInContext(driverFunction('axAct'),context);
  const pending=context.axAct({doc:'doc',ref:'e1',action:'click',approvedSubmit:{
    url:'https://example.com/submit',method:'post',enctype:'application/x-www-form-urlencoded',digest:'a'.repeat(64)}});
  if(matched)assert.equal((await pending).code,'OK');
  else await assert.rejects(pending,/browser_submit_payload_unverifiable/);
  assert.equal(dispatches,1,'receipt settlement never replays the action');
});
