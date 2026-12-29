import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { test } from 'node:test';
import { DriverClient, NATIVE_TEST_TIMEOUT_MS, loadAppBridge, loadPageAgent } from './support.mjs';

const executable=process.env.UNBOUND_TEST_CHROMIUM;
async function open(t,html,routes={},transform) {
  const server=createServer((request,response)=>{
    const route=routes[request.url.split('?')[0]];
    if(route){route(request,response);return;}
    response.setHeader('Content-Type','text/html; charset=utf-8');response.end(html);
  });
  await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve));
  t.after(()=>new Promise(resolve=>{server.closeAllConnections();server.close(resolve);}));
  const client=new DriverClient({authorize:()=>({allow:true})});
  t.after(async()=>{if(client.child.exitCode===null)await client.close();});
  if(transform) {
    const initialized=await client.command('initialize',{browserExecutable:executable,bridgeName:'__ubcAgent_test',bridgeSource:await loadAppBridge('__ubcAgent_test'),agentName:'__ubcAx_typing',agentSource:transform(await loadPageAgent('__ubcAx_typing')),width:1280,height:2200});
    assert.equal(initialized.result?.ready,true);
  } else await client.start({executable,agentName:'__ubcAx_typing'});
  await client.command('navigate',{url:`http://127.0.0.1:${server.address().port}/`});
  const snap=(await client.command('axSnapshot',{})).result;
  return {client,snap,node:name=>snap.nodes.find(n=>n.name===name && n.actionable)};
}
const fields=`<!doctype html><meta charset="utf-8"><title>start</title>
  <form action="/search"><input aria-label="Query" id="q" style="min-height:44px" value="original"></form>
  <textarea aria-label="Notes"></textarea><div contenteditable aria-label="Draft" role="textbox"></div>
  <input aria-label="Long" maxlength="5000" oninput="document.getElementById('proof').textContent='exact:'+this.value.length+':'+(this.value==='abcdefghij'.repeat(this.value.length/10))"><p id="proof"></p>
  <script>for(const el of document.querySelectorAll("textarea,[contenteditable]"))el.addEventListener("input",()=>document.title=JSON.stringify(el.isContentEditable?Array.from(el.childNodes,n=>n.textContent).join('\\n'):el.value));</script>
  <script>window.keys=[];document.addEventListener('keyup',e=>{window.keys.push(e.code+':'+e.keyCode);document.title='keys:'+window.keys.join(',');});</script>`;
test('email input replaces and appends exact text with trusted input',{timeout:NATIVE_TEST_TIMEOUT_MS},async t=>{
  const {client}=await open(t,`<title>start</title><input type="email" aria-label="Email" value="old@example.test">
    <script>document.querySelector('input').addEventListener('input',e=>document.title=e.isTrusted?'exact-'+['alex@example.test','alex@example.test.more',''].indexOf(e.target.value):'synthetic');</script>`);
  for(const [text,clear,expected] of [['alex@example.test',true,'alex@example.test'],['.more',false,'alex@example.test.more'],['',true,'']]) {
    const snap=(await client.command('axSnapshot',{})).result;
    const ref=snap.nodes.find(n=>n.name==='Email' && n.actionable).ref;
    const reply=await client.command('axAct',{doc:snap.doc,ref,action:'type',text,clear});
    assert.equal(reply.result?.code,'OK',JSON.stringify(reply));
    assert.equal((await client.command('axSnapshot',{})).result.title,'exact-'+['alex@example.test','alex@example.test.more',''].indexOf(expected));
  }
});
for(const text of ['abc\ndef','xyz\rq','abc\tdef']) {
  test(`single-line type refuses control ${JSON.stringify(text)} before input`,{timeout:NATIVE_TEST_TIMEOUT_MS},async t=>{
    let searched=0;
    const {client,snap,node}=await open(t,fields,{'/search':(_,response)=>{searched++;response.end('<title>results</title>');}});
    const answer=(await client.command('axAct',{doc:snap.doc,ref:node('Query').ref,action:'type',text,clear:true})).result;
    const after=(await client.command('axSnapshot',{})).result;
    assert.equal(answer.code,'INVALID');assert.equal(searched,0);
    assert.equal(after.nodes.find(n=>n.name==='Query' && n.actionable).value,'original');
    assert.equal(after.title,'start');
  });
}
for(const name of ['Notes','Draft']) {
  test(`multiline type preserves newlines in ${name}`,{timeout:NATIVE_TEST_TIMEOUT_MS},async t=>{
    const {client,snap,node}=await open(t,fields);
    const text='line one\nline two\n';
    const answer=(await client.command('axAct',{doc:snap.doc,ref:node(name).ref,action:'type',text})).result;
    assert.equal(answer.code,'OK');
    const after=(await client.command('axSnapshot',{})).result;
    assert.equal(after.title,JSON.stringify(text));
  });
}
test('Unicode type keeps exact text',{timeout:NATIVE_TEST_TIMEOUT_MS},async t=>{
  const {client,snap,node}=await open(t,fields);
  const text='Zagreb – Ćevapi 🍢 é 👩‍👩‍👧';
  const answer=(await client.command('axAct',{doc:snap.doc,ref:node('Long').ref,action:'type',text})).result;
  assert.equal(answer.code,'OK');
  assert.equal((await client.command('axSnapshot',{})).result.nodes.find(n=>n.name==='Long' && n.actionable).value,text);
});
for(const length of [20,200,1000]) {
  test(`native type completes ${length} characters exactly`,{timeout:NATIVE_TEST_TIMEOUT_MS},async t=>{
    const {client,snap,node}=await open(t,fields);
    const text='abcdefghij'.repeat(length/10);
    const started=performance.now();
    const answer=(await client.command('axAct',{doc:snap.doc,ref:node('Long').ref,action:'type',text},22000)).result;
    assert.equal(answer.code,'OK');
    assert.ok(performance.now()-started<5000,'bounded typing must complete well within its 15-second limit');
    const after=(await client.command('axSnapshot',{})).result;
    assert.equal(after.nodes.find(n=>n.name==='Long' && n.actionable).value,length>300?text.slice(0,299)+'…':text);
    assert.ok(after.text.includes(`exact:${length}:true`),'the page confirms the entire value, including text beyond the snapshot limit');
  });
}
test('native typed tail gives legacy key handlers a physical code',{timeout:NATIVE_TEST_TIMEOUT_MS},async t=>{
  const {client,snap,node}=await open(t,fields);
  const answer=(await client.command('axAct',{doc:snap.doc,ref:node('Long').ref,action:'type',text:'helloaz9'})).result;
  assert.equal(answer.code,'OK');
  assert.equal((await client.command('axSnapshot',{})).result.title,'keys:KeyA:65,KeyZ:90,Digit9:57');
});
test('every tail event rechecks focus before sending more text',{timeout:NATIVE_TEST_TIMEOUT_MS},async t=>{
  const {client,snap,node}=await open(t,`<title>start</title><input aria-label="Query" id="q"><input type="password" id="pw" aria-label="Password">
    <script>q.addEventListener('keyup',()=>{pw.focus();});pw.addEventListener('input',()=>document.title='secret received input');</script>`);
  const answer=(await client.command('axAct',{doc:snap.doc,ref:node('Query').ref,action:'type',text:'abcdefgh'})).result;
  assert.equal(answer.code,'TIMEOUT');
  assert.equal((await client.command('axSnapshot',{})).result.title,'start');
});
test('JS selection that navigates is acknowledged once',{timeout:NATIVE_TEST_TIMEOUT_MS},async t=>{
  let navigations=0;
  const {client,snap,node}=await open(t,`<title>start</title><select aria-label="Jump to" onchange="location.href='/next'"><option value="a">Alpha</option><option value="b">Beta</option></select>`,
    {'/next':(_,response)=>{navigations++;response.end('<title>arrived</title>');}});
  const reply=await client.command('axAct',{doc:snap.doc,ref:node('Jump to').ref,action:'select',values:['b']});
  assert.equal(reply.result?.code,'OK',JSON.stringify(reply));assert.equal(reply.result.navigated,true);
  assert.equal(navigations,1);assert.equal((await client.command('axSnapshot',{})).result.title,'arrived');
});
for(const method of ['DOM.describeNode','Accessibility.getFullAXTree']) {
  test(`${method} omits raw secrets before the observation reader`,{timeout:NATIVE_TEST_TIMEOUT_MS},async t=>{
    const {client,snap}=await open(t,`<form aria-label="Login form"><input type="password" aria-label="Password" value="attr-secret-123"><input aria-label="Card number" value="4111111111111111"><button>Sign in</button></form>`);
    const form=snap.nodes.find(n=>n.role==='form');
    const target=(await client.command('axObservationTarget',{doc:snap.doc,ref:form.ref})).result;
    const args=method==='DOM.describeNode'?{backendNodeId:target.backendNodeId,depth:1,pierce:true}:{};
    const reply=(await client.command('axObservationCdp',{doc:snap.doc,method,args})).result;
    if(method==='DOM.describeNode')assert.ok(reply.node.backendNodeId);
    else assert.ok(reply.nodes.some(n=>n.name?.value==='Sign in'));
    assert.doesNotMatch(JSON.stringify(reply),/attr-secret-123|4111111111111111|"attributes"|"nodeValue"/);
  });
}

for(const phase of ['input','keydown']) {
  test(`focus jump on ${phase} prevents any input in a secret field`,{timeout:NATIVE_TEST_TIMEOUT_MS},async t=>{
    const {client,snap,node}=await open(t,`<title>start</title><input aria-label="Query" id="q"><input type="password" id="pw" aria-label="Password">
      <script>q.addEventListener('${phase}',()=>pw.focus());pw.addEventListener('input',()=>document.title='secret received input');</script>`);
    const answer=(await client.command('axAct',{doc:snap.doc,ref:node('Query').ref,action:'type',text:'abcdefgh'})).result;
    assert.equal(answer.code,'TIMEOUT');
    const after=(await client.command('axSnapshot',{})).result;
    assert.equal(after.title,'start');
    assert.equal(after.nodes.find(n=>n.name==='Query' && n.actionable).value,'abcde');
  });
}

test('an explicit JS timeout stays unknown even when its URL changes',{timeout:NATIVE_TEST_TIMEOUT_MS},async t=>{
  const {client,snap,node}=await open(t,`<select aria-label="Jump to"><option value="a">Alpha</option><option value="b">Beta</option></select>`,{},source=>{
    const marker="typeof dispatchBrowserAction === 'function' ? dispatchBrowserAction(input) : act(input)";
    assert.ok(source.includes(marker));
    return source.replace(marker,"(()=>{location.hash='moved';return {ok:false,code:'TIMEOUT',beforeRev:0,afterRev:0,changedRefs:[]};})()");
  });
  const answer=(await client.command('axAct',{doc:snap.doc,ref:node('Jump to').ref,action:'select',values:['b']})).result;
  assert.equal(answer.code,'TIMEOUT');assert.equal(answer.ok,false);assert.equal(answer.navigated,true);
});
