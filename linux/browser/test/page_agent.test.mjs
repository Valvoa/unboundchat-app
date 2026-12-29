import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { createServer } from 'node:http';
import { test } from 'node:test';

import { browserIsAvailable, DriverClient, NATIVE_TEST_TIMEOUT_MS } from './support.mjs';

const executable = process.env.UNBOUND_TEST_CHROMIUM || '/snap/bin/chromium';
const available = await browserIsAvailable(executable);
if (process.env.UNBOUND_TEST_CHROMIUM) assert.ok(available);
const options = available ? { timeout:NATIVE_TEST_TIMEOUT_MS * 2 } :
  { skip:'test Chromium is not executable' };

async function fixture() {
  const hits = [];
  const foreign = createServer((request,response) => {
    response.setHeader('Content-Type','text/html; charset=utf-8');
    response.end('<label>Foreign field<input name="foreign"></label>');
  });
  await new Promise(resolve => foreign.listen(0,'127.0.0.1',resolve));
  const foreignBase = `http://127.0.0.1:${foreign.address().port}`;
  const server = createServer((request,response) => {
    const path = new URL(request.url,'http://fixture.invalid').pathname;
    hits.push([path,request.method]);
    response.setHeader('Content-Type','text/html; charset=utf-8');
    if (path === '/large') {
      response.end('<main>'+Array.from({length:3100},(_,i)=>`<p>Row ${i}</p>`).join('')+'</main><iframe src="/frame"></iframe>');
    } else if (path === '/frame') {
      response.end('<label>Frame field<input name="frame"></label>');
    } else if (path === '/next') {
      response.end('<title>Next page</title><h1>Arrived</h1>');
    } else if (path === '/api') {
      response.end('received');
    } else {
      response.end(`<!doctype html><title>Shop</title>
        <header><a href="/next">Home</a><a href="/login">Sign in</a></header>
        <main><h1>Running shoes</h1>
          <img src="/shoe.png" alt="Running shoe" width="50" height="20">
          <p>Reference card 4111 1111 1111 1111</p>
          <label id="searchLabel">Search products</label>
          <input aria-labelledby="searchLabel" placeholder="e.g. shoes" id="search">
          <ul><li>Pegasus 41 — €129 <button id="cart">Add to cart</button></li></ul>
          <button id="more" style="margin-top:2200px">Load more</button>
          <div style="position:relative;height:100px"><button id="covered">Covered target</button>
          <div id="cover" role="dialog" aria-label="Cookies"
            style="position:absolute;left:0;top:0;width:200px;height:70px;background:white;z-index:99">
            <button id="accept" onclick="this.parentElement.remove()">Accept all</button></div></div>
          <div id="shadow"></div>
          <iframe src="/frame"></iframe>
          <iframe src="${foreignBase}/foreign"></iframe>
          <input id="controlled" aria-label="Controlled value">
          <div id="editable" contenteditable aria-label="Notes"></div>
          <select aria-label="Size"><option value="s">Small</option><option value="m">Medium</option></select>
          <label><input type="checkbox" id="checked">Gift wrap</label>
          <button id="confirm" onclick="document.title=confirm('Continue?')?'Accepted':'Declined'">Confirm</button>
          <button id="spa" onclick="fetch('/api',{method:'POST',body:'ok'}).then(()=>document.title='SPA done')">SPA POST</button>
          <button id="rerender" onclick="this.outerHTML='<button id=rerender>New control</button>'">Replace control</button>
          <a href="/next" target="_blank">Open new tab</a>
          <form method="post" action="/api"><button type="submit">Send form</button></form>
          <form method="get" action="/next"><input name="q"><button type="submit">Search</button></form>
          <button>Display settings</button><button>Facebook</button>
        </main><script>
          console.log('shop ready');
          document.querySelector('#shadow').attachShadow({mode:'open'}).innerHTML='<button id="inside">Shadow action</button>';
          document.querySelector('#controlled').addEventListener('input',function(){
            if(this.value==='new value') document.title='Controlled OK'; else this.value='';
          });
          document.querySelector('#cart').onclick=()=>{
            let span=document.createElement('span');span.textContent='Added';document.querySelector('li').append(span);
          };
        </script>`);
    }
  });
  await new Promise(resolve => server.listen(0,'127.0.0.1',resolve));
  return { base:`http://127.0.0.1:${server.address().port}`, hits,
    close:()=>Promise.all([new Promise(resolve => server.close(resolve)),
      new Promise(resolve => foreign.close(resolve))]) };
}

test('page agent snapshots and acts with opaque refs in Chromium', options, async t => {
  const site = await fixture();
  t.after(site.close);
  const client = new DriverClient({authorize:()=>({allow:true})});
  t.after(()=>{if(client.child.exitCode===null)client.child.kill('SIGKILL')});
  await client.start({executable,agentName:'__ubcAx_native'});
  const opened = await client.command('navigate',{url:site.base});
  assert.equal(opened.result.url,site.base+'/');
  const first = (await client.command('axSnapshot',{max_chars:30000})).result;
  const images = (await client.command('getImages',{})).result;
  assert.equal(images.length,1);
  assert.equal(images[0].src,`${site.base}/shoe.png`);
  assert.equal(images[0].alt,'Running shoe');
  const boxes = (await client.command('annotations',{})).result;
  assert.ok(boxes.boxes.some(box=>box.ref===first.nodes.find(node=>node.name==='Add to cart').ref));
  const frameBox = first.nodes.find(node=>node.ref.startsWith('f')&&node.name==='Frame field'&&node.role==='textbox');
  assert.equal(frameBox.view,'offscreen');
  assert.ok(!boxes.boxes.some(box=>box.ref===frameBox.ref), 'below-fold frame refs have no screenshot boxes');
  const consoleResult = (await client.command('console',{clear:true})).result;
  assert.ok(consoleResult.console_messages.some(item=>item.text==='shop ready'));
  assert.equal((await client.command('console',{})).result.total_messages,0);
  assert.ok(first, 'snapshot returns data');
  assert.match(first.text,/listitem[\s\S]*Pegasus 41[\s\S]*Add to cart/);
  assert.doesNotMatch(first.text,/4111 1111 1111 1111/);
  const search = first.nodes.find(node=>node.role==='textbox'&&node.name==='Search products');
  assert.equal(search.hint,'e.g. shoes');
  assert.match(first.doc,/^[a-f0-9]{32}$/);
  assert.ok(first.nodes.every(node=>!('dataset' in node)));
  const byName = name => first.nodes.find(node=>node.name===name);
  assert.ok(byName('Shadow action'));
  assert.ok(first.nodes.some(node=>node.name==='Frame field' || node.name==='Frame field'));
  const foreignFrame = first.frames.find(frame=>frame.origin!==site.base);
  assert.ok(foreignFrame,'cross-origin frame is reported');
  assert.equal(foreignFrame.opaque,true);
  assert.ok(first.nodes.some(node=>node.ref.startsWith('f')&&node.name==='Foreign field'));
  assert.equal(byName('Load more').view,'offscreen');
  const cart = await client.command('axAct',{doc:first.doc,ref:byName('Add to cart').ref,action:'click'});
  assert.equal(cart.result.code,'OK');
  const delta = (await client.command('axSnapshot',{since:first.rev})).result;
  assert.equal(delta.delta?.baseRev,first.rev);
  assert.ok(delta.delta?.updated.length || delta.delta?.added.length);
  const stale = await client.command('axAct',{doc:first.doc,ref:'e999999',action:'click'});
  assert.equal(stale.result.code,'STALE_REF');
  const shadow = await client.command('axAct',{doc:first.doc,ref:byName('Shadow action').ref,action:'click'});
  assert.equal(shadow.result.code,'OK');
  const controlled = await client.command('axAct',{doc:first.doc,ref:byName('Controlled value').ref,
    action:'fill',text:'new value'});
  assert.equal(controlled.result.code,'OK');
  assert.equal((await client.command('axAct',{doc:first.doc,ref:byName('Notes').ref,
    action:'fill',text:'Editable note'})).result.code,'OK');
  assert.equal((await client.command('axSnapshot',{})).result.title,'Controlled OK');
  const covered = await client.command('axAct',{doc:first.doc,ref:byName('Covered target').ref,action:'click'});
  assert.equal(covered.result.code,'COVERED');
  assert.match(JSON.stringify(covered.result.detail),/Cookies|Accept all/);
  const accept = await client.command('axAct',{doc:first.doc,ref:byName('Accept all').ref,action:'click'});
  assert.equal(accept.result.code,'OK');
  const second = (await client.command('axSnapshot',{since:first.rev})).result;
  assert.ok(second.rev > first.rev);
  const post = await client.command('axClassify',{ref:byName('Send form').ref,action:'click'});
  assert.equal(post.result.effect,'transmit');
  const get = await client.command('axClassify',{ref:byName('Search').ref,action:'click'});
  assert.equal(get.result.effect,'navigate');
  assert.equal((await client.command('axClassify',{ref:byName('Display settings').ref,action:'click'})).result.risk,'none');
  assert.equal((await client.command('axClassify',{ref:byName('Facebook').ref,action:'click'})).result.risk,'none');
  const spa = await client.command('axAct',{doc:first.doc,ref:byName('SPA POST').ref,action:'click'});
  assert.equal(spa.result.code,'OK');
  assert.ok(site.hits.some(([path,method])=>path==='/api'&&method==='POST'));
  const size = byName('Size');
  assert.equal((await client.command('axAct',{doc:first.doc,ref:size.ref,
    action:'select',values:['Medium']})).result.code,'OK');
  const check = byName('Gift wrap');
  assert.equal((await client.command('axAct',{doc:first.doc,ref:check.ref,
    action:'check',checked:true})).result.code,'OK');
  const frameField = first.nodes.find(node=>node.ref.startsWith('f')&&
    node.name==='Frame field'&&node.role==='textbox');
  assert.ok(frameField, 'iframe refs are namespaced');
  assert.equal((await client.command('axAct',{doc:first.doc,ref:frameField.ref,
    action:'fill',text:'Inside frame'})).result.code,'OK');
  assert.equal((await client.command('axAct',{doc:first.doc,ref:byName('Replace control').ref,
    action:'click'})).result.code,'OK');
  assert.equal((await client.command('axAct',{doc:first.doc,ref:byName('Replace control').ref,
    action:'click'})).result.code,'STALE_REF');
  const offscreen = await client.command('axAct',{doc:first.doc,ref:byName('Load more').ref,
    action:'click'});
  assert.equal(offscreen.result.code,'OK');
  const confirmation = await client.command('axAct',{doc:first.doc,ref:byName('Confirm').ref,
    action:'click'});
  assert.equal(confirmation.result.code,'NEEDS_USER');
  assert.equal((await client.command('dialogState',{})).result.type,'confirm');
  assert.equal((await client.command('answerDialog',{accept:false,...await dialogIds(client)})).result.answered,true);
  await client.command('axSnapshot',{});
  assert.equal((await client.command('axSnapshot',{})).result.title,'Declined');
  const accepted = await client.command('axAct',{doc:first.doc,ref:byName('Confirm').ref,
    action:'click'});
  assert.equal(accepted.result.code,'NEEDS_USER');
  assert.equal((await client.command('answerDialog',{accept:true,...await dialogIds(client)})).result.answered,true);
  assert.equal((await client.command('axSnapshot',{})).result.title,'Accepted');
  const popup = await client.command('axAct',{doc:first.doc,ref:byName('Open new tab').ref,
    action:'click'});
  assert.ok(popup.result, JSON.stringify(popup));
  assert.equal(popup.result.code,'OK');
  const arrived = (await client.command('axSnapshot',{})).result;
  assert.equal(arrived.url,site.base+'/',JSON.stringify({popup:popup.result,hits:site.hits}));
  assert.equal(popup.result.new_tab_ids.length,1);
  await client.command('tabsSwitch',{tab_id:popup.result.new_tab_ids[0]});
  assert.equal((await client.command('axSnapshot',{})).result.url,site.base+'/next');
  await client.close();
});

test('v2 POST form needs an exact approved payload', options, async t => {
  const site = await fixture();
  t.after(site.close);
  const client = new DriverClient({authorize:()=>({allow:true})});
  t.after(()=>{if(client.child.exitCode===null)client.child.kill('SIGKILL')});
  await client.start({executable,agentName:'__ubcAx_submit'});
  await client.command('navigate',{url:site.base});
  const snap = (await client.command('axSnapshot',{})).result;
  const button = snap.nodes.find(node=>node.name==='Send form');
  const effect = (await client.command('axClassify',{ref:button.ref,action:'click'})).result;
  assert.equal(effect.effect,'transmit');
  const blocked = await client.command('axAct',{doc:snap.doc,ref:button.ref,action:'click'});
  assert.equal(blocked.error?.code,'browser_submit_payload_unverifiable');
  await client.command('navigate',{url:site.base});
  const afterBlocked = (await client.command('axSnapshot',{})).result;
  assert.ok(afterBlocked,JSON.stringify(client.messages.at(-1)));
  const freshButton = afterBlocked.nodes.find(node=>node.name==='Send form');
  assert.ok(freshButton,JSON.stringify(afterBlocked));
  const freshEffect = (await client.command('axClassify',{ref:freshButton.ref,action:'click'})).result;
  const digest = createHash('sha256').update(JSON.stringify(freshEffect.payload_fields),'utf8').digest('hex');
  const approved = await client.command('axAct',{doc:afterBlocked.doc,ref:freshButton.ref,
    action:'click',approvedSubmit:{url:freshEffect.action_url,method:'post',
      enctype:'application/x-www-form-urlencoded',digest}});
  assert.equal(approved.result?.code,'OK',JSON.stringify({approved,
    blocks:client.messages.filter(message=>message.event==='navigationBlocked')}));
  assert.ok(site.hits.some(([path,method])=>path==='/api'&&method==='POST'));
  await client.close();
});


test('frame merge stays inside the snapshot node budget', options, async t => {
  const site=await fixture();t.after(site.close);
  const client=new DriverClient({authorize:()=>({allow:true})});
  t.after(()=>{if(client.child.exitCode===null)client.child.kill('SIGKILL')});
  await client.start({executable,agentName:'__ubcAx_merge'});
  await client.command('navigate',{url:site.base+'/large'});
  const snap=(await client.command('axSnapshot',{max_chars:50000})).result;
  assert.ok(snap.nodes.length<=3000);
  assert.equal(snap.scanLimited,true);
  assert.equal(snap.truncated,true);
  await client.close();
});

async function dialogIds(client) {
  const state = (await client.command('dialogState',{})).result;
  return {tab_id:state.tab_id,page_id:state.page_id,dialog_id:state.dialog_id};
}
