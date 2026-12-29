import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { test } from 'node:test';
import { DriverClient, NATIVE_TEST_TIMEOUT_MS, loadPageAgent } from './support.mjs';

const executable=process.env.UNBOUND_TEST_CHROMIUM || '/snap/bin/chromium';
test('native finish stays bounded when navigation suspends animation frames', {timeout:15000}, async t=>{
  const {chromium}=await import(process.env.UNBOUND_TEST_PLAYWRIGHT || '../node_modules/playwright-core/index.mjs');
  const browser=await chromium.launch({executablePath:executable,headless:true});
  t.after(()=>browser.close());
  const page=await browser.newPage();
  await page.setContent('<button>Submit once</button>');
  await page.evaluate(await loadPageAgent('finishAgent'));
  const answer=await page.evaluate(async()=>{
    const snap=window.finishAgent.snapshot();
    const prepared=await window.finishAgent.prepareInput({doc:snap.doc,
      ref:snap.nodes.find(n=>n.name==='Submit once' && n.actionable).ref,action:'click'});
    if(prepared.code!=='OK')return prepared;
    // A pending navigation may stop frames before the old document retires.
    const original=window.requestAnimationFrame;
    window.requestAnimationFrame=()=>0;
    let timer;
    try {
      return await Promise.race([
        window.finishAgent.finishInput({doc:snap.doc,ticket:prepared.ticket}),
        new Promise(resolve=>{timer=setTimeout(()=>resolve({code:'TEST_DEADLINE'}),7000);}),
      ]);
    } finally {clearTimeout(timer);window.requestAnimationFrame=original;}
  });
  assert.equal(answer.code,'TIMEOUT');
  assert.equal(answer.input,'native');
});
test('ref-bound input is trusted, checked once, and reports movement', {timeout:NATIVE_TEST_TIMEOUT_MS*2},async t=>{
  const server=createServer((request,response)=>{
    response.setHeader('Content-Type','text/html');
    response.end(`<!doctype html><style>body{margin:20px}#inner{height:100px;overflow:auto}button,input{min-height:44px}</style>
      <button id="click" onclick="document.title=event.isTrusted?'trusted':'synthetic'">Click once</button>
      <input aria-label="Text" id="text"><input aria-label="Secret" type="password" value="fixture-private-value-483">
      <select aria-label="Choice"><option value="a">Alpha</option><option value="b">Beta</option></select>
      <div id="inner" aria-label="Inner" tabindex="0"><p style="height:700px">Start</p><p>Last item</p></div>
      <script>document.querySelector('#text').addEventListener('input',e=>document.title=e.isTrusted?'trusted text':'synthetic text');</script>`);
  });
  await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve));
  t.after(()=>new Promise(resolve=>server.close(resolve)));
  const client=new DriverClient({authorize:()=>({allow:true})});
  t.after(async()=>{if(client.child.exitCode===null)await client.close();});
  await client.start({executable,agentName:'__ubcAx_actions'});
  await client.command('navigate',{url:`http://127.0.0.1:${server.address().port}`});
  const snap=(await client.command('axSnapshot',{})).result;
  const coordinate=(await client.command('axCoordinate',{doc:snap.doc,x:60,y:40})).result;
  assert.equal(coordinate.code,'OK');assert.equal(coordinate.ref,snap.nodes.find(node=>node.name==='Click once' && node.actionable).ref);
  const node=name=>snap.nodes.find(node=>node.name===name && node.actionable);
  const backend=(await client.command('axObservationTarget',{doc:snap.doc,ref:node('Click once').ref})).result;
  assert.ok(Number.isSafeInteger(backend.backendNodeId));
  assert.deepEqual((await client.command('axObservationTarget',{doc:snap.doc,ref:node('Secret').ref})).result,{});
  const denied=await client.command('axObservationCdp',{doc:snap.doc,method:'Runtime.evaluate',args:{expression:'arbitrary'}});
  assert.equal(denied.error.code,'browser_invalid_request');
  const sanitized=(await client.command('axSanitize',{doc:snap.doc,texts:['fixture-private-value-483 reflected']})).result;
  assert.doesNotMatch(sanitized.texts.join(' '),/fixture-private-value-483/);
  const measurements={},results={};
  for(const [name,args] of Object.entries({click:{ref:node('Click once').ref,action:'click'},
    type:{ref:node('Text').ref,action:'type',text:'abcdefghijklmnopqrst'},
    select:{ref:node('Choice').ref,action:'select',values:['b']},
    scroll:{ref:snap.scrollRoots.find(ref=>ref!==snap.nodes.find(node=>node.tag==='html')?.ref),action:'scroll',direction:'down',amount:100}})) {
    const start=performance.now();results[name]=(await client.command('axAct',{doc:snap.doc,...args})).result;
    measurements[name]=Math.round(performance.now()-start);
  }
  console.log('action_latency_ms '+JSON.stringify(measurements));
  assert.equal(results.click.input,'native');
  assert.equal(results.type.input,'native');
  assert.equal((await client.command('axSnapshot',{})).result.title,'trusted text');
  assert.equal(results.scroll.movement.moved,true);
  const refused=await client.command('axAct',{doc:snap.doc,ref:node('Secret').ref,action:'type',text:'never'});
  assert.equal(refused.result.code,'NEEDS_USER');
  const stale=await client.command('axAct',{doc:'0'.repeat(32),ref:node('Text').ref,action:'type',text:'never'});
  assert.equal(stale.result.code,'STALE_REF');
  const key=await client.command('axAct',{doc:snap.doc,ref:node('Text').ref,action:'press',key:'Backspace'});
  assert.equal(key.result.input,'native');
  assert.equal((await client.command('axSnapshot',{})).result.nodes.find(item=>item.ref===node('Text').ref).value,'abcdefghijklmnopqrs');
  assert.equal((await client.command('axAct',{doc:snap.doc,ref:node('Text').ref,action:'press',key:'Control+A'})).result.code,'OK');
  await client.command('axAct',{doc:snap.doc,ref:node('Text').ref,action:'press',key:'Backspace'});
  assert.equal((await client.command('axSnapshot',{})).result.nodes.find(item=>item.ref===node('Text').ref).value,undefined); // Empty public values are omitted by the snapshot model.
});

test('continuations retain each frame, mark partial walks, and end', {timeout:NATIVE_TEST_TIMEOUT_MS*2},async t=>{
  const server=createServer((request,response)=>{
    response.setHeader('Content-Type','text/html');
    response.end(request.url==='/child' ? '<h1>Child marker</h1><input aria-label="Child value">' :
      '<iframe src="/child"></iframe><main>'+Array.from({length:3401},(_,i)=>`<p>Row ${i}</p>`).join('')+'</main>');
  });
  await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve));
  t.after(()=>new Promise(resolve=>server.close(resolve)));
  const client=new DriverClient({authorize:()=>({allow:true})});
  t.after(async()=>{if(client.child.exitCode===null)await client.close();});
  await client.start({executable,agentName:'__ubcAx_continuations'});
  await client.command('navigate',{url:`http://127.0.0.1:${server.address().port}`});
  let snap=(await client.command('axSnapshot',{max_chars:1000})).result;
  const first=snap,parts=[snap.text];let chunks=0,cached=0;
  assert.ok(first.continuation);
  for(let n=0;snap.continuation && n<250;n++) {
    const reply=await client.command('axSnapshot',{max_chars:1000,continuation:snap.continuation});
    assert.ok(reply.result,JSON.stringify(reply.error));snap=reply.result;parts.push(snap.text);
    assert.equal(snap.doc,first.doc);assert.ok(snap.nodes.length<=3000);
    if(snap.isContinuation){cached++;assert.deepEqual(snap.nodes,[]);assert.deepEqual(snap.frames,[]);}
    if(snap.scanChunk){chunks++;assert.equal(snap.isContinuation,false);}
  }
  assert.equal(snap.truncated,false);assert.ok(cached>0);assert.ok(chunks>0);
  assert.match(parts.join('\n'),/Row 3400/);assert.match(parts.join('\n'),/Child marker/);
  const borrowed=await client.command('axSnapshot',{continuation:{...first.continuation,doc:'0'.repeat(32)}});
  assert.equal(borrowed.error.code,'browser_invalid_request');
  assert.equal(borrowed.error.reason,'stale_continuation');
});

test('native helper refuses stale/covered targets and never falls back after timeout',async()=>{
  const {nativeAction}=await import('../native_actions.mjs');
  let inputs=0,js=0;
  const call=async(method)=>{
    if(method==='prepareInput')return {code:'OK',ticket:1,point:{x:10,y:20},route:'native'};
    if(method==='act'){js++;return {code:'OK'};}
    return {code:'OK'};
  };
  const result=await nativeAction({input:{doc:'owner',ref:'opaque',action:'click'},call,
    send:async()=>{inputs++;throw new Error('timeout');},targetObject:async()=>null,isCurrent:()=>true});
  assert.equal(result.code,'TIMEOUT');assert.equal(inputs,1);assert.equal(js,0);
  const retired=await nativeAction({input:{doc:'owner',ref:'opaque',action:'click'},call,
    send:async()=>{inputs++;},targetObject:async()=>null,isCurrent:()=>false});
  assert.equal(retired.code,'STALE_REF');assert.equal(inputs,1);
  const covered=await nativeAction({input:{doc:'owner',ref:'opaque',action:'click'},
    call:async method=>method==='prepareInput'?{code:'COVERED'}:{code:'OK'},
    send:async()=>{inputs++;},targetObject:async()=>null,isCurrent:()=>true});
  assert.equal(covered.code,'COVERED');assert.equal(inputs,1);
});


test('frame, covering and Stop fences prevent further input or late success',async()=>{
  const {nativeAction}=await import('../native_actions.mjs');
  let sends=0,checks=0,current=true;
  const base={input:{doc:'owner',ref:'opaque',action:'click'},
    targetObject:async()=>null,isCurrent:()=>current,
    call:async method=>method==='prepareInput'?{code:'OK',ticket:1,point:{x:10,y:20}}:
      method==='recheckInput'?{code:++checks>1?'COVERED':'OK'}:{code:'OK'},
    send:async()=>{sends++;}};
  const frame=await nativeAction({...base,validateFrame:async()=>false});
  assert.equal(frame.code,'FRAME_UNAVAILABLE');assert.equal(sends,0);
  const covered=await nativeAction(base);
  assert.equal(covered.code,'TIMEOUT');assert.equal(sends,1);
  checks=0;
  const stopped=await nativeAction({...base,
    call:async method=>method==='prepareInput'?{code:'OK',ticket:1,point:{x:10,y:20}}:{code:'OK'},
    send:async()=>{sends++;current=false;}});
  assert.equal(stopped.code,'TIMEOUT');assert.equal(sends,2);
});

test('Stop during target recheck sends no input; Stop during finish stays unknown',async t=>{
  const {nativeAction}=await import('../native_actions.mjs');
  for(const phase of ['recheckInput','finishInput']) {
    await t.test(phase,async()=>{
    let current=true,sends=0;
    const result=await nativeAction({input:{doc:'owner',ref:'opaque',action:'click'},
      targetObject:async()=>null,isCurrent:()=>current,
      call:async method=>{
        if(method===phase)current=false;
        return method==='prepareInput'?{code:'OK',ticket:1,point:{x:10,y:20}}:{code:'OK'};
      },send:async()=>{sends++;}});
    assert.equal(result.code,phase==='recheckInput'?'STALE_REF':'TIMEOUT',phase);
    assert.equal(sends,phase==='recheckInput'?0:3,phase);
    });
  }
});


test('personal fields keep editing and redaction; secrets refuse both transports', {timeout:NATIVE_TEST_TIMEOUT_MS*2}, async t=>{
  const {chromium}=await import(process.env.UNBOUND_TEST_PLAYWRIGHT || '../node_modules/playwright-core/index.mjs');
  const html='<input aria-label="Find city" value="Private City"><input aria-label="Password" type="password" value="fixture-secret-91">';
  await t.test('JS policy',async t=>{
  const browser=await chromium.launch({executablePath:executable,headless:true});
  t.after(()=>browser.close());
  const page=await browser.newPage();
  await page.setContent(html);
  await page.evaluate(await loadPageAgent('policyAgent'));
  const js=await page.evaluate(async()=>{
    const snap=window.policyAgent.snapshot();
    const city=snap.nodes.find(n=>n.name==='Find city' && n.actionable);
    const secret=snap.nodes.find(n=>n.name==='Password' && n.actionable);
    const refused=await window.policyAgent.act({doc:snap.doc,ref:secret.ref,action:'fill',text:'never'});
    const allowed=await window.policyAgent.act({doc:snap.doc,ref:city.ref,action:'fill',text:'Zagreb'});
    return {snap,refused,allowed,city:document.querySelector('input').value,
      secret:document.querySelector('input[type=password]').value,after:window.policyAgent.snapshot()};
  });
  assert.equal(js.refused.code,'NEEDS_USER');
  assert.equal(js.secret,'fixture-secret-91');
  assert.equal(js.allowed.code,'OK');assert.equal(js.allowed.input,'js');assert.equal(js.city,'Zagreb');
  assert.equal(js.after.nodes.find(n=>n.name==='Find city' && n.actionable).value,'<redacted>');
  assert.doesNotMatch(JSON.stringify(js.snap),/Private City|fixture-secret-91/);
  });
  await t.test('native policy',async t=>{
  const server=createServer((request,response)=>{response.setHeader('Content-Type','text/html');response.end(html.replace('value="Private City"','value="Private City" oninput="document.title=this.value"'));});
  await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve));
  t.after(()=>new Promise(resolve=>server.close(resolve)));
  const client=new DriverClient({authorize:()=>({allow:true})});
  t.after(async()=>{if(client.child.exitCode===null)await client.close();});
  await client.start({executable,agentName:'__ubcAx_policy'});
  await client.command('navigate',{url:`http://127.0.0.1:${server.address().port}`});
  const snap=(await client.command('axSnapshot',{})).result;
  const node=name=>snap.nodes.find(n=>n.name===name && n.actionable);
  const refused=(await client.command('axAct',{doc:snap.doc,ref:node('Password').ref,action:'fill',text:'never'})).result;
  assert.equal(refused.code,'NEEDS_USER');
  const allowed=(await client.command('axAct',{doc:snap.doc,ref:node('Find city').ref,action:'fill',text:'Zagreb'})).result;
  assert.equal(allowed.code,'OK');assert.equal(allowed.input,'native');
  const after=(await client.command('axSnapshot',{})).result;
  assert.equal(after.nodes.find(n=>n.name==='Find city' && n.actionable).value,'<redacted>');
  assert.doesNotMatch(JSON.stringify(after),/Private City|Zagreb|fixture-secret-91/);
  });
});

test('completed input distinguishes a new-document finish from an explicit timeout',async t=>{
  const {nativeAction}=await import('../native_actions.mjs');
  for(const code of ['STALE_REF','OK','TIMEOUT'])await t.test(code,async()=>{
    let current=true,delivered=0,interrupted=0;
    const answer=await nativeAction({input:{doc:'old-document',ref:'opaque',action:'click'},
      call:async method=>{
        if(method==='prepareInput')return {code:'OK',ticket:1,point:{x:10,y:20},route:'native'};
        if(method==='finishInput'){current=false;return {code};}
        return {code:'OK'};
      },send:async()=>{},targetObject:async()=>null,isCurrent:()=>current,
      onInputDelivered:()=>delivered++,onInputInterrupted:()=>interrupted++});
    assert.equal(answer.code,'TIMEOUT');assert.equal(delivered,1);
    assert.equal(interrupted,code==='TIMEOUT'?0:1);
  });
});

for (const key of ['Enter','Space']) test(`activation ${key} key-down is acknowledged before a retiring document loses key-up`, async()=>{
  const {nativeAction}=await import('../native_actions.mjs');
  let current=true,delivered=0,interrupted=0,activations=0;
  const result=await nativeAction({input:{doc:'old',ref:'e1',action:'press',key},
    call:async method=>method==='prepareInput'?{code:'OK',ticket:1,point:{x:10,y:20},route:'native'}:{code:'OK'},
    targetObject:async()=> 'target',isCurrent:()=>current,
    send:async(method,args)=>{if(method==='Input.dispatchKeyEvent' && args.type==='keyDown'){activations++;current=false;}},
    onInputDelivered:()=>delivered++,onInputInterrupted:()=>interrupted++});
  assert.equal(result.code,'TIMEOUT');
  // Only Enter activates a form on key-down; Space activation requires key-up.
  assert.equal(delivered,key==='Enter'?1:0);
  assert.equal(interrupted,key==='Enter'?1:0);
  assert.equal(activations,1,'input is never replayed');
});
