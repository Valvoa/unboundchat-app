import assert from 'node:assert/strict';
import {createServer} from 'node:http';
import {test} from 'node:test';
import {readFile} from 'node:fs/promises';
import vm from 'node:vm';
import {loadPageAgent} from './support.mjs';
import {nativeAction} from '../native_actions.mjs';

async function fixture(t,html) {
  const {chromium}=await import(process.env.UNBOUND_TEST_PLAYWRIGHT || '../node_modules/playwright-core/index.mjs');
  let searches=0;
  const server=createServer((req,res)=>{
    res.setHeader('Content-Type','text/html');
    if(req.url.startsWith('/search?')){searches++;res.end('<h1>Search results</h1><p>Weather results</p>');}
    else res.end(html);
  });
  await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve));
  const url=`http://127.0.0.1:${server.address().port}`;
  const browser=await chromium.launch({executablePath:process.env.UNBOUND_TEST_CHROMIUM,headless:true});
  t.after(async()=>{await browser.close();server.closeAllConnections();await new Promise(resolve=>server.close(resolve));});
  const page=await browser.newPage();
  await page.route('**/*',route=>route.request().url().startsWith(url+'/')?route.continue():route.abort());
  await page.addInitScript(await loadPageAgent('agent'));
  await page.goto(url);
  return {page,searches:()=>searches};
}

test('GET search receipt survives the real Enter key-down navigation before key-up',async t=>{
  const {page,searches}=await fixture(t,'<form action="/search" method="get"><input aria-label="Search" name="q" value="weather"></form>');
  const snap=await page.evaluate(()=>window.agent.snapshot());
  const ref=snap.nodes.find(node=>node.role==='textbox' || node.role==='searchbox').ref;
  const cdp=await page.context().newCDPSession(page);
  let current=true,delivered=0,interrupted=0;
  page.on('framenavigated',frame=>{if(frame===page.mainFrame())current=false;});
  const result=await nativeAction({input:{doc:snap.doc,ref,action:'press',key:'Enter'},
    call:(method,input)=>page.evaluate(({method,input})=>window.agent[method](input),{method,input}),
    isCurrent:()=>current,
    targetObject:async input=>(await cdp.send('Runtime.evaluate',{
      expression:`window.agent.inputTarget(${JSON.stringify(input)})`})).result.objectId,
    send:async(method,args)=>{
      await cdp.send(method,args);
      // Force the legitimate scheduling boundary: commit arrives before the
      // caller can recheck the old target for key-up. No input is replayed.
      if(method==='Input.dispatchKeyEvent' && args.type==='keyDown')await page.waitForURL('**/search?q=weather');
    },onInputDelivered:()=>delivered++,onInputInterrupted:()=>interrupted++});
  assert.equal(result.code,'TIMEOUT','transport leaves reconciliation to its navigation owner');
  assert.equal(delivered,1);assert.equal(interrupted,1);assert.equal(searches(),1);
  assert.match(await page.evaluate(()=>window.agent.extract().text),/Weather results/);
});

test('large native reads are bounded and continuation reaches the final fact',async t=>{
  const {page}=await fixture(t,Array.from({length:1500},(_,i)=>`<p>Unique fact ${i}: ${'public information '.repeat(8)}</p>`).join(''));
  let next=await page.evaluate(()=>window.agent.extract({max_chars:2000}));
  assert.equal(next.truncated,true);assert.ok(next.continuation);
  const texts=[];
  for(let part=0;part<300;part++){
    assert.ok(next.text.length<=2020);
    texts.push(next.text);
    if(!next.continuation)break;
    next=await page.evaluate(continuation=>window.agent.extract({max_chars:2000,continuation}),next.continuation);
    assert.equal(next.code,'OK');
  }
  assert.equal(next.continuation,null);
  assert.match(texts.join('\n'),/Unique fact 1499:/);
});


test('real detached empty iframe cannot cancel its still-readable parent',async t=>{
  const {page}=await fixture(t,'<h1>Parent public fact</h1><iframe srcdoc="<p>Child</p>"></iframe>');
  const cdp=await page.context().newCDPSession(page);
  await cdp.send('Page.enable');
  const {frameTree}=await cdp.send('Page.getFrameTree');
  const child=frameTree.childFrames[0].frame.id;
  const state={primaryFrameIds:new Set([frameTree.frame.id,child]),pageSession:{send:async method=>{
    if(method==='Page.getFrameTree')await removal;
    return cdp.send(method);
  }}};
  cdp.on('Page.frameDetached',({frameId})=>state.primaryFrameIds.delete(frameId));
  const source=await readFile(process.env.UNBOUND_TEST_DRIVER_SOURCE || new URL('../driver.mjs',import.meta.url),'utf8');
  const definitions=['frameTreeIds','isEmptyChildNavigation','blockDisallowedDocumentNavigation']
    .map(name=>source.match(new RegExp(`^(?:async )?function ${name}\\([^]*?^}`, 'm'))[0]).join('\n');
  const events=[];
  const context=vm.createContext({tabState:()=>state,isCurrentNavigationOwner:()=>true,
    recordNavigationBlock:()=>events.push('blocked'),enqueueOutput:async event=>events.push(event),emitDiagnostic:()=>{}});
  vm.runInContext(definitions,context);
  const removal=page.evaluate(()=>document.querySelector('iframe').remove());
  await context.blockDisallowedDocumentNavigation({frameId:child,url:'about:blank'},{frameId:frameTree.frame.id});
  await removal;
  assert.equal((await cdp.send('Page.getFrameTree')).frameTree.childFrames,undefined);
  assert.deepEqual(events,[]);
  assert.match(await page.evaluate(()=>window.agent.extract().text),/Parent public fact/);
});
