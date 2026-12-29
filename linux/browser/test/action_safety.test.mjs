import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { test } from 'node:test';
import { DriverClient, NATIVE_TEST_TIMEOUT_MS } from './support.mjs';
const executable=process.env.UNBOUND_TEST_CHROMIUM;
test('shadow-root input accepts native typing',{timeout:NATIVE_TEST_TIMEOUT_MS*2},async t=>{
  const server=createServer((q,r)=>{r.setHeader('Content-Type','text/html');r.end(`<!doctype html><title>start</title><x-search></x-search>
    <script>customElements.define('x-search',class extends HTMLElement{constructor(){super();
      this.attachShadow({mode:'open'}).innerHTML="<input aria-label='Search catalog' style='min-height:44px'>";
      this.shadowRoot.querySelector('input').addEventListener('input',e=>document.title='v:'+e.target.value);}});</script>`);});
  await new Promise(res=>server.listen(0,'127.0.0.1',res));
  t.after(()=>new Promise(res=>server.close(res)));
  const client=new DriverClient({authorize:()=>({allow:true})});
  t.after(async()=>{if(client.child.exitCode===null)await client.close();});
  await client.start({executable,agentName:'__ubcAx_shadow'});
  await client.command('navigate',{url:`http://127.0.0.1:${server.address().port}`});
  const snap=(await client.command('axSnapshot',{})).result;
  const ref=snap.nodes.find(n=>n.name==='Search catalog' && n.actionable)?.ref;
  assert.ok(ref,'shadow input has a ref');
  const typed=(await client.command('axAct',{doc:snap.doc,ref,action:'type',text:'hello'})).result;
  const after=(await client.command('axSnapshot',{})).result;
  const press=(await client.command('axAct',{doc:after.doc,ref,action:'press',key:'Backspace'})).result;
  const after2=(await client.command('axSnapshot',{})).result;
  assert.equal(typed.code,'OK');
  assert.equal(after.title,'v:hello');
  assert.equal(press.code,'OK');
  assert.equal(after2.title,'v:hell');
});

test('keyup-driven suggestions react to type',{timeout:NATIVE_TEST_TIMEOUT_MS*2},async t=>{
  const server=createServer((q,r)=>{r.setHeader('Content-Type','text/html');r.end(`<!doctype html><title>start</title>
    <input aria-label="Destination" style="min-height:44px" onkeyup="document.title='suggest:'+this.value">`);});
  await new Promise(res=>server.listen(0,'127.0.0.1',res));
  t.after(()=>new Promise(res=>server.close(res)));
  const client=new DriverClient({authorize:()=>({allow:true})});
  t.after(async()=>{if(client.child.exitCode===null)await client.close();});
  await client.start({executable,agentName:'__ubcAx_keyup'});
  await client.command('navigate',{url:`http://127.0.0.1:${server.address().port}`});
  const snap=(await client.command('axSnapshot',{})).result;
  const ref=snap.nodes.find(n=>n.name==='Destination' && n.actionable).ref;
  const typed=(await client.command('axAct',{doc:snap.doc,ref,action:'type',text:'Zag'})).result;
  const after=(await client.command('axSnapshot',{})).result;
  assert.equal(after.title,'suggest:Zag');
});

test('coordinate click on indexed canvas requires takeover before input',{timeout:NATIVE_TEST_TIMEOUT_MS*2},async t=>{
  const server=createServer((q,r)=>{r.setHeader('Content-Type','text/html');r.end(`<!doctype html><title>start</title>
    <canvas id="map" aria-label="Seat map" width="400" height="200" style="margin:40px;border:1px solid"
      onclick="document.title='hit:'+event.offsetX+','+event.offsetY"></canvas>`);});
  await new Promise(res=>server.listen(0,'127.0.0.1',res));
  t.after(()=>new Promise(res=>server.close(res)));
  const client=new DriverClient({authorize:()=>({allow:true})});
  t.after(async()=>{if(client.child.exitCode===null)await client.close();});
  await client.start({executable,agentName:'__ubcAx_canvas'});
  await client.command('navigate',{url:`http://127.0.0.1:${server.address().port}`});
  const snap=(await client.command('axSnapshot',{})).result;
  assert.ok(snap.nodes.find(n=>n.name==='Seat map' && n.actionable),'the canvas is indexed and actionable');
  // Requested point: 20px into the canvas from its top-left (canvas at ~48,48 incl. margin+border).
  const coord=(await client.command('axCoordinate',{doc:snap.doc,x:70,y:70})).result;
  assert.equal(coord.code,'NEEDS_USER');
  assert.equal((await client.command('axSnapshot',{})).result.title,'start');
});

test('covered-after-hover + navigation is not reported as a successful click',{timeout:NATIVE_TEST_TIMEOUT_MS*2},async t=>{
  let clicked=0;
  const server=createServer((q,r)=>{
    if(q.url==='/clicked'){clicked++;r.end('ok');return;}
    r.setHeader('Content-Type','text/html');
    r.end(q.url==='/next'?'<title>next</title><p>Next page</p>':`<!doctype html><title>start</title>
      <div id="cover" style="display:none;position:fixed;inset:0;background:#fff;z-index:9">Promo</div>
      <button style="margin:40px;min-height:44px" onmouseover="document.getElementById('cover').style.display='block';setTimeout(()=>location.href='/next',50)"
        onclick="fetch('/clicked',{keepalive:true})">Buy now</button>`);
  });
  await new Promise(res=>server.listen(0,'127.0.0.1',res));
  t.after(()=>new Promise(res=>server.close(res)));
  const client=new DriverClient({authorize:()=>({allow:true})});
  t.after(async()=>{if(client.child.exitCode===null)await client.close();});
  await client.start({executable,agentName:'__ubcAx_upgrade'});
  await client.command('navigate',{url:`http://127.0.0.1:${server.address().port}`});
  const snap=(await client.command('axSnapshot',{})).result;
  const ref=snap.nodes.find(n=>n.name==='Buy now' && n.actionable).ref;
  const reply=await client.command('axAct',{doc:snap.doc,ref,action:'click'});
  assert.equal(clicked,0,'click handler should not have run');
  assert.notEqual(reply.result?.code,'OK','a click that never happened was reported OK');
});

test('re-rendered target after native input',{timeout:NATIVE_TEST_TIMEOUT_MS*2},async t=>{
  const server=createServer((q,r)=>{r.setHeader('Content-Type','text/html');r.end(`<!doctype html><title>start</title>
    <div id="box"><label><input type="checkbox" id="agree"> Agree to terms</label></div>
    <div id="tbox"><input aria-label="Coupon" id="coupon" style="min-height:44px"></div>
    <script>
      window.toggles=0;
      document.addEventListener('change',e=>{ if(e.target.id!=='agree')return; toggles++;
        // React-style keyed re-render: replace the node, keep state.
        const checked=e.target.checked; document.getElementById('box').innerHTML='<label><input type="checkbox" id="agree"'+(checked?' checked':'')+'> Agree to terms</label>';
        document.title='toggles:'+toggles; });
      document.addEventListener('input',e=>{ if(e.target.id!=='coupon')return; const v=e.target.value;
        document.getElementById('tbox').innerHTML='<input aria-label="Coupon" id="coupon" style="min-height:44px">';
        document.getElementById('coupon').value=v; document.title='coupon:'+v; });
    </script>`);});
  await new Promise(res=>server.listen(0,'127.0.0.1',res));
  t.after(()=>new Promise(res=>server.close(res)));
  const client=new DriverClient({authorize:()=>({allow:true})});
  t.after(async()=>{if(client.child.exitCode===null)await client.close();});
  await client.start({executable,agentName:'__ubcAx_rerender'});
  await client.command('navigate',{url:`http://127.0.0.1:${server.address().port}`});
  let snap=(await client.command('axSnapshot',{})).result;
  const agree=snap.nodes.find(n=>n.role==='checkbox' && n.actionable);
  const check=(await client.command('axAct',{doc:snap.doc,ref:agree.ref,action:'check',checked:true})).result;
  let after=(await client.command('axSnapshot',{})).result;
  const coupon=after.nodes.find(n=>n.name==='Coupon' && n.actionable);
  const typed=(await client.command('axAct',{doc:after.doc,ref:coupon.ref,action:'fill',text:'SAVE10'})).result;
  after=(await client.command('axSnapshot',{})).result;
  assert.equal(after.title,'coupon:SAVE10');
  assert.equal(check.code,'TIMEOUT');
  assert.equal(typed.code,'TIMEOUT');
  assert.notEqual(check.code,'STALE_REF','check effect happened but was reported as a retryable stale ref');
  assert.notEqual(typed.code,'STALE_REF','typing happened but was reported as a retryable stale ref');
});

test('press Enter on an actionable non-focusable ref',{timeout:NATIVE_TEST_TIMEOUT_MS*2},async t=>{
  const server=createServer((q,r)=>{r.setHeader('Content-Type','text/html');r.end(`<!doctype html><title>start</title>
    <div role="button" style="padding:20px" onclick="document.title='opened'">Open menu</div>
    <script>document.addEventListener('keydown',e=>{if(e.key==='Escape')document.title='esc:'+e.isTrusted});</script>`);});
  await new Promise(res=>server.listen(0,'127.0.0.1',res));
  t.after(()=>new Promise(res=>server.close(res)));
  const client=new DriverClient({authorize:()=>({allow:true})});
  t.after(async()=>{if(client.child.exitCode===null)await client.close();});
  await client.start({executable,agentName:'__ubcAx_press'});
  await client.command('navigate',{url:`http://127.0.0.1:${server.address().port}`});
  const snap=(await client.command('axSnapshot',{})).result;
  const button=snap.nodes.find(n=>n.name==='Open menu');
  const reply=await client.command('axAct',{doc:snap.doc,ref:button.ref,action:'press',key:'Enter'});
  const after=(await client.command('axSnapshot',{})).result;
  assert.equal(reply.result?.code,'OK');
  assert.equal(reply.result.input,'js');
  assert.equal(after.title,'opened');
});

test('Tab does not wait for navigation when none was requested', {timeout:NATIVE_TEST_TIMEOUT_MS},async t=>{
  const server=createServer((q,r)=>{r.setHeader('Content-Type','text/html');r.end('<input aria-label="First"><input aria-label="Next">');});
  await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve));
  t.after(()=>new Promise(resolve=>server.close(resolve)));
  const client=new DriverClient({authorize:()=>({allow:true})});
  t.after(async()=>{if(client.child.exitCode===null)await client.close();});
  await client.start({executable,agentName:'__ubcAx_tabTail'});
  await client.command('navigate',{url:`http://127.0.0.1:${server.address().port}`});
  const snap=(await client.command('axSnapshot',{})).result;
  const ref=snap.nodes.find(n=>n.name==='First' && n.actionable).ref;
  const start=performance.now();
  const reply=(await client.command('axAct',{doc:snap.doc,ref,action:'press',key:'Tab'})).result;
  const elapsed=performance.now()-start;
  assert.equal(reply.code,'OK');assert.equal(reply.input,'native');
  assert.ok(elapsed<450,`Tab took ${elapsed.toFixed(1)} ms without any navigation`);
});

test('DOMSnapshot reply carries no secret field value',{timeout:NATIVE_TEST_TIMEOUT_MS*2},async t=>{
  const server=createServer((q,r)=>{r.setHeader('Content-Type','text/html');r.end(`<!doctype html><title>start</title>
    <input aria-label="Password" type="password" id="pw"><textarea aria-label="Card number">4111 1111 1111 1111</textarea>
    <script>document.getElementById('pw').value='hunter2-probe-secret';</script>`);});
  await new Promise(res=>server.listen(0,'127.0.0.1',res));
  t.after(()=>new Promise(res=>server.close(res)));
  const client=new DriverClient({authorize:()=>({allow:true})});
  t.after(async()=>{if(client.child.exitCode===null)await client.close();});
  await client.start({executable,agentName:'__ubcAx_dsnap'});
  await client.command('navigate',{url:`http://127.0.0.1:${server.address().port}`});
  const snap=(await client.command('axSnapshot',{})).result;
  const reply=await client.command('axObservationCdp',{doc:snap.doc,method:'DOMSnapshot.captureSnapshot',
    args:{computedStyles:[],includePaintOrder:true,includeDOMRects:true}});
  const text=JSON.stringify(reply.result ?? reply.error);
  assert.ok(!text.includes('hunter2-probe-secret'));
  assert.ok(!text.includes('4111 1111'));
  assert.ok(reply.result.documents[0].nodes.backendNodeId.length>0);
  assert.ok(reply.result.documents[0].layout.bounds.length>0);
  assert.equal(reply.result.strings,undefined);
});

test('select and exact date retain their JS route inside nested transformed frames', {timeout:NATIVE_TEST_TIMEOUT_MS},async t=>{
  const server=createServer((q,r)=>{
    r.setHeader('Content-Type','text/html');
    r.end(q.url==='/child'?`<select aria-label="Frame choice" onchange="document.title='choice:'+this.value"><option value="a">Alpha</option><option value="b">Beta</option></select>
      <input type="date" aria-label="Frame date" value="2026-10-07" onchange="document.title='date:'+this.value">`:
      q.url==='/outer'?'<iframe src="/child" width="500" height="300"></iframe>':
      '<iframe src="/outer" width="600" height="400" style="transform:translateX(10px)"></iframe>');
  });
  await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve));
  t.after(()=>new Promise(resolve=>server.close(resolve)));
  const client=new DriverClient({authorize:()=>({allow:true})});
  t.after(async()=>{if(client.child.exitCode===null)await client.close();});
  await client.start({executable,agentName:'__ubcAx_frameRoutes'});
  await client.command('navigate',{url:`http://127.0.0.1:${server.address().port}`});
  const snap=(await client.command('axSnapshot',{})).result;
  for(const [name,args] of [['Frame choice',{action:'select',values:['b']}],['Frame date',{action:'fill',text:'2026-10-08'}]]) {
    const ref=snap.nodes.find(n=>n.name===name && n.actionable)?.ref;
    assert.match(ref,/^f\d+e/);
    const answer=(await client.command('axAct',{doc:snap.doc,ref,...args})).result;
    assert.equal(answer.code,'OK',JSON.stringify(answer));assert.equal(answer.input,'js');
  }
  const after=(await client.command('axSnapshot',{})).result;
  assert.equal(after.nodes.find(n=>n.name==='Frame date' && n.actionable).value,'2026-10-08');
  assert.equal(after.nodes.find(n=>n.name==='Frame choice' && n.actionable).options.find(option=>option.label==='Beta').selected,true);
});

test('native secret fields permit navigation keys and select while refusing edits', {timeout:NATIVE_TEST_TIMEOUT_MS},async t=>{
  const server=createServer((q,r)=>{r.setHeader('Content-Type','text/html');r.end(`<input aria-label="Password" type="password" value="private-fixture"><button>Next</button>
    <select aria-label="API token"><option value="a">Alpha</option><option value="b">Beta</option></select>
    <script>document.addEventListener('keydown',e=>{if(e.key==='Enter')e.preventDefault();});</script>`);});
  await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve));
  t.after(()=>new Promise(resolve=>server.close(resolve)));
  const client=new DriverClient({authorize:()=>({allow:true})});
  t.after(async()=>{if(client.child.exitCode===null)await client.close();});
  await client.start({executable,agentName:'__ubcAx_nativePolicy'});
  await client.command('navigate',{url:`http://127.0.0.1:${server.address().port}`});
  const snap=(await client.command('axSnapshot',{})).result;
  const ref=snap.nodes.find(n=>n.name==='Password' && n.actionable).ref;
  for(const key of ['x',' ','Space','Backspace','Delete']) {
    const reply=(await client.command('axAct',{doc:snap.doc,ref,action:'press',key})).result;
    assert.equal(reply.code,'NEEDS_USER',key);
  }
  for(const key of ['Enter','Tab','Escape','ArrowLeft','ArrowRight','ArrowUp','ArrowDown','Home','End','PageDown','PageUp']) {
    const reply=(await client.command('axAct',{doc:snap.doc,ref,action:'press',key})).result;
    assert.equal(reply.code,'OK',key);assert.equal(reply.input,'native');
  }
  const select=snap.nodes.find(n=>n.name==='API token' && n.actionable).ref;
  const reply=(await client.command('axAct',{doc:snap.doc,ref:select,action:'select',values:['b']})).result;
  assert.equal(reply.code,'OK');assert.equal(reply.input,'js');
});
