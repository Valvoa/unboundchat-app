import assert from 'node:assert/strict';
import { test } from 'node:test';
import { loadPageAgent } from './support.mjs';

async function pageFor(t, html) {
  const {chromium}=await import(process.env.UNBOUND_TEST_PLAYWRIGHT || '../node_modules/playwright-core/index.mjs');
  const browser=await chromium.launch({executablePath:process.env.UNBOUND_TEST_CHROMIUM,headless:true});
  t.after(()=>browser.close());
  const page=await browser.newPage();await page.setContent(html);
  const source=await loadPageAgent('reviewAgent');
  await page.evaluate(source);
  return page;
}

test('JS arrows and page keys finish their key pair without a retryable refusal', async t=>{
  const page=await pageFor(t,`<input aria-label="City" id="city"><script>
    window.moves=0;window.ups=0;
    city.addEventListener('keydown',e=>{if(['ArrowDown','ArrowUp','PageDown','PageUp'].includes(e.key))window.moves++;});
    city.addEventListener('keyup',()=>window.ups++);
  </script>`);
  const replies=await page.evaluate(async()=>{
    const snap=window.reviewAgent.snapshot(),ref=snap.nodes.find(n=>n.name==='City').ref;
    const codes=[];
    for(const key of ['ArrowDown','ArrowUp','PageDown','PageUp'])codes.push((await window.reviewAgent.act({doc:snap.doc,ref,action:'press',key})).code);
    return {codes,moves:window.moves,ups:window.ups};
  });
  assert.deepEqual(replies,{codes:['OK','OK','OK','OK'],moves:4,ups:4});
});

test('secret policy blocks editing but permits navigation keys and selection on JS and native preparation',async t=>{
  const page=await pageFor(t,`<input aria-label="Password" type="password" value="private-fixture"><button>Next</button>
    <select aria-label="API token"><option value="a">Alpha</option><option value="b">Beta</option></select>
    <script>document.addEventListener('keydown',e=>{if(e.key==='Enter')e.preventDefault();});</script>`);
  const result=await page.evaluate(async()=>{
    const snap=window.reviewAgent.snapshot(),field=snap.nodes.find(n=>n.name==='Password').ref;
    const selector=snap.nodes.find(n=>n.name==='API token').ref;
    const out=[];
    for(const args of [
      {action:'fill',text:'never'},{action:'type',text:'never'},
      ...['x',' ','Space','Backspace','Delete'].map(key=>({action:'press',key})),
      ...['Enter','Tab','Escape','ArrowLeft','ArrowRight','ArrowUp','ArrowDown','Home','End','PageDown','PageUp'].map(key=>({action:'press',key})),
      {action:'select',ref:selector,values:['b']},
    ]) {
      const input={doc:snap.doc,ref:field,...args};
      out.push({action:args.action,key:args.key,prepared:(await window.reviewAgent.prepareInput(input)).code,
        js:(await window.reviewAgent.act(input)).code});
    }
    return {out,value:document.querySelector('input').value,selection:document.querySelector('select').value};
  });
  for(const [index,item] of result.out.entries()) {
    assert.equal(item.prepared,index<7?'NEEDS_USER':'OK',JSON.stringify(item));
    assert.equal(item.js,index<7?'NEEDS_USER':'OK',JSON.stringify(item));
  }
  assert.equal(result.value,'private-fixture');assert.equal(result.selection,'b');
});

test('multi-select keeps every old choice when any requested choice is invalid',async t=>{
  const page=await pageFor(t,`<select multiple aria-label="Many choices"><option value="a" selected>Alpha</option><option value="b">Beta</option><option value="c" selected>Gamma</option><option value="d" disabled>Closed</option></select>
    <script>window.changes=0;document.querySelector('select').addEventListener('change',()=>window.changes++);</script>`);
  const result=await page.evaluate(async()=>{
    const snap=window.reviewAgent.snapshot(),ref=snap.nodes.find(n=>n.name==='Many choices').ref,out=[];
    for(const values of [['b','missing'],['b','d'],['b','b']]) {
      const reply=await window.reviewAgent.act({doc:snap.doc,ref,action:'select',values});
      out.push({code:reply.code,selected:Array.from(document.querySelector('select').selectedOptions,option=>option.value),changes:window.changes});
    }
    const valid=await window.reviewAgent.act({doc:snap.doc,ref,action:'select',values:['b','c']});
    return {out,valid:valid.code,selected:Array.from(document.querySelector('select').selectedOptions,option=>option.value),changes:window.changes};
  });
  assert.deepEqual(result.out,Array.from({length:3},()=>({code:'INVALID',selected:['a','c'],changes:0})));
  assert.equal(result.valid,'OK');assert.deepEqual(result.selected,['b','c']);assert.equal(result.changes,1);
});

test('coordinate targeting refuses indexed children within an SVG surface',async t=>{
  const page=await pageFor(t,`<svg width="300" height="200"><rect role="button" aria-label="Seat" width="300" height="200" onclick="document.title='clicked'"></rect></svg>`);
  const result=await page.evaluate(()=>{
    const snap=window.reviewAgent.snapshot();
    return {indexed:snap.nodes.some(n=>n.name==='Seat' && n.actionable),
      reply:window.reviewAgent.coordinateRef({doc:snap.doc,x:30,y:30})};
  });
  assert.equal(result.indexed,true);assert.equal(result.reply.code,'NEEDS_USER');
});


test('coordinate targeting accepts an SVG glyph inside an ordinary button',async t=>{
  const page=await pageFor(t,`<button aria-label="Close dialog" style="margin:40px;width:60px;height:60px"><svg width="40" height="40" viewBox="0 0 40 40"><path d="M5 5L35 35M35 5L5 35" stroke="black" stroke-width="8"/></svg></button>`);
  const result=await page.evaluate(()=>{
    const snap=window.reviewAgent.snapshot(),box=document.querySelector('button').getBoundingClientRect();
    return {ref:snap.nodes.find(n=>n.name==='Close dialog' && n.actionable).ref,
      reply:window.reviewAgent.coordinateRef({doc:snap.doc,x:box.x+box.width/2,y:box.y+box.height/2})};
  });
  assert.equal(result.reply.code,'OK');assert.equal(result.reply.ref,result.ref);
});

test('JS type refuses control text before focus or field changes',async t=>{
  const page=await pageFor(t,`<input aria-label="Query" value="original"><script>window.inputs=0;window.focuses=0;document.querySelector('input').addEventListener('input',()=>window.inputs++);document.querySelector('input').addEventListener('focus',()=>window.focuses++);</script>`);
  const result=await page.evaluate(async()=>{
    const snap=window.reviewAgent.snapshot(),ref=snap.nodes.find(n=>n.name==='Query').ref,replies=[];
    for(const text of ['x\ry','x\ty','x\ny'])replies.push((await window.reviewAgent.act({doc:snap.doc,ref,action:'type',text,clear:true})).code);
    return {replies,value:document.querySelector('input').value,inputs:window.inputs,focuses:window.focuses};
  });
  assert.deepEqual(result,{replies:['INVALID','INVALID','INVALID'],value:'original',inputs:0,focuses:0});
});
