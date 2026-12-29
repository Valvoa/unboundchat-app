// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { chromium } from '../../../../../linux/browser/node_modules/playwright-core/index.mjs';

const actions = readFileSync('lib/services/agent/browser/browser_page_action_script.dart', 'utf8')
  .split("const browserPageActionSource = r'''\n")[1].split("\n''';")[0];
const source = readFileSync('lib/services/agent/browser/browser_page_agent_script.dart', 'utf8')
  .split("const browserPageAgentSource = r'''\n")[1].split("\n''';")[0]
  .replace('// __UBC_ACTION_MODULE__', actions+'\n// __UBC_ACTION_MODULE__')
  .replace('__UBC_AGENT_KEY__', '"agent"');
// Keep the existing standalone modes for focused fixture investigations.
const batch = process.argv[2] === '--batch';
const cases = batch ? JSON.parse(process.argv[3]) : [process.argv.slice(2)];
assert.ok(Array.isArray(cases) && cases.length > 0, 'expected a nonempty case batch');
for (const args of cases) {
  assert.ok(Array.isArray(args) && args.length > 0 && args.every(arg => typeof arg === 'string'));
  assert.ok(['states', 'reads', 'bounds', 'seam', 'visibleText', 'cookieText',
    'continuation', 'order', 'modal', 'pruning', 'round4', 'timing',
    'sensitivity', 'polish', 'rework', 'table', 'text'].includes(args[0]), `unknown case ${args[0]}`);
}
assert.equal(new Set(cases.map(args => args.join(' '))).size, cases.length, 'duplicate cases');
const caseTimeoutMs = 120000;
const cleanupTimeoutMs = 5000;
const batchTimeoutMs = cases.length * (caseTimeoutMs + cleanupTimeoutMs) + 60000;
// A hard stop also bounds browser launch/cleanup if the transport stops replying.
const watchdog = batch ? setTimeout(() => {
  console.error(`Page understanding batch exceeded ${batchTimeoutMs} ms`);
  process.exit(1);
}, batchTimeoutMs) : undefined;
async function deadline(operation, milliseconds, label) {
  let timer;
  try {
    return await Promise.race([operation, new Promise((_, reject) => {
      timer = setTimeout(() => reject(new Error(`${label} exceeded ${milliseconds} ms`)), milliseconds);
    })]);
  } finally {
    clearTimeout(timer);
  }
}
let chromiumLaunches = 0;
chromiumLaunches++;
const browser = await chromium.launch({
  executablePath: process.env.UNBOUND_TEST_CHROMIUM || '/snap/bin/chromium',
  headless: true,
});
const results = [];
try {
  for (const args of cases) {
    const name = args.join(' ');
    const output = [];
    const log = message => batch ? output.push(message) : console.log(message);
    let context;
    let error;
    try {
      const operation = (async () => {
        context = await browser.newContext({ viewport: { width: 900, height: 700 } });
        await runCase(context, args[0], args[1], log);
      })();
      if (batch) await deadline(operation, caseTimeoutMs, name);
      else await operation;
    } catch (failure) {
      error = failure.stack || String(failure);
      // A failed context allocation or browser crash invalidates the entire batch.
      if (!context || !browser.isConnected()) throw failure;
    } finally {
      // Closing the context cancels a timed-out evaluation before the next case.
      // A cleanup failure is fatal: isolation of later results cannot be trusted.
      if (context) await deadline(context.close(), cleanupTimeoutMs, `${name} cleanup`);
    }
    assert.ok(browser.isConnected(), 'Chromium disconnected during the batch');
    results.push({ name, passed: error === undefined, stdout: output.join('\n'), error });
    if (batch) console.log(JSON.stringify({ type: 'case', name, passed: error === undefined }));
    if (!batch && error) throw new Error(error);
  }
} finally {
  await browser.close();
  clearTimeout(watchdog);
}
if (batch) console.log(JSON.stringify({ chromiumLaunches, results }));

async function runCase(context, mode, variant, log) {
  const page = await context.newPage();
  // No remote sites or downloaded upstream code run in this fixture.
  await page.route('**/*', route => route.abort());
  await page.setContent(`<main><div><span>Price: €129</span></div>
    <p>Grade <span>A</span></p><div id="host"><button slot="action">Slotted buy</button></div></main>`);
  await page.evaluate(() => {
    document.querySelector('#host').attachShadow({ mode: 'open' }).innerHTML = '<slot name="action"></slot>';
  });
  await page.evaluate(source);
  const first = await page.evaluate(() => window.agent.snapshot());
  assert.equal(first.text.split('Price: €129').length - 1, 1);
  assert.match(first.text, /Grade A/);
  assert.equal(first.nodes.filter(node => node.name === 'Slotted buy').length, 1);
  const ref = first.nodes.find(node => node.name === 'Slotted buy').ref;
  const next = await page.evaluate(() => window.agent.snapshot());
  assert.equal(next.nodes.find(node => node.name === 'Slotted buy').ref, ref);
  if (mode === 'states') {
    await page.setContent(`<label>Gift<input id="check" type="checkbox" checked></label>
      <button aria-expanded="false" aria-pressed="mixed" disabled>More</button>
      <input type="date" aria-label="Arrival" required readonly min="2026-01-01" max="2026-12-31" aria-invalid="true">
      <select aria-label="Size"><option selected>Medium</option></select>
      <div id="scroll" style="width:100px;height:40px;overflow:auto"><div style="width:300px;height:200px">Inside</div></div>`);
    await page.evaluate(source);
    const state = await page.evaluate(() => window.agent.snapshot());
    assert.match(state.text, /checked=true/);
    assert.match(state.text, /expanded=false/);
    assert.match(state.text, /pressed="mixed"/);
    assert.match(state.text, /disabled=true/);
    assert.match(state.text, /required=true/);
    assert.match(state.text, /readOnly=true/);
    assert.match(state.text, /invalid="true"/);
    assert.match(state.text, /format="YYYY-MM-DD"/);
    assert.equal(state.nodes.some(n=>n.role==='option'),false);
    assert.equal(state.nodes.find(n=>n.role==='combobox').optionsCount,1);
    assert.equal(state.scrollRoots.length, 1);
    const scroll = state.nodes.find(n => n.ref === state.scrollRoots[0]);
    assert.ok(scroll?.scroll.x.max > 0 && scroll.scroll.y.max > 0);
    assert.equal(scroll.actionable, undefined);
    await page.evaluate(()=>{const el=document.querySelector('#scroll');el.style.direction='rtl';el.scrollLeft=-100;});
    const rtl=await page.evaluate(()=>window.agent.snapshot());
    assert.equal(rtl.nodes.find(n=>n.ref===scroll.ref).scroll.x.position,100);

  }
  if (mode === 'reads') {
    await page.setContent(`<main><div>Safe price €49</div><input type="password" value="synthetic-secret">
      <div contenteditable aria-label="Password"><span>part-one</span><span>part-two</span></div><p>synthetic-secret reflected</p>
      <div style="height:30px;overflow:hidden"><p style="margin-top:60px">Clipped fact</p></div>
      <div style="position:relative"><p>Covered fact</p><div role="dialog" aria-label="Overlay" style="position:absolute;inset:0;background:white"></div></div>
      <a href="https://example.com/next?token=private" rel="next">Next</a></main>`);
    await page.evaluate(source);
    const state = await page.evaluate(() => window.agent.snapshot());
    assert.doesNotMatch(JSON.stringify(state), /synthetic-secret|part-one|part-two/);
    const nativeNames=await page.evaluate(()=>window.agent.sanitizeObservationText(['synthetic-secret','Safe label']));
    assert.deepEqual(nativeNames,{code:'OK',texts:['<redacted>','Safe label']});
    assert.equal((await page.evaluate(()=>window.agent.sanitizeObservationText(Array(3001).fill('safe')))).code,'INVALID');

    const search = await page.evaluate(() => window.agent.search({text:'price'}));
    assert.equal(search.matches.length, 1);
    assert.equal((await page.evaluate(()=>window.agent.search({text:'pr.ce',mode:'regex'}))).matches.length,1);
    assert.equal((await page.evaluate(()=>window.agent.search({text:'a?a?a?aaaa',mode:'regex'}))).code,'INVALID');
    assert.equal(search.matches[0].text, 'Safe price €49');
    assert.equal((await page.evaluate(() => window.agent.search({text:'synthetic-secret'}))).matches.length, 0);
    const read = await page.evaluate(() => window.agent.extract());
    assert.match(read.text, /Safe price €49/);
    assert.doesNotMatch(JSON.stringify(read), /synthetic-secret|part-one|part-two|Clipped fact|Covered fact/);
    assert.equal((await page.evaluate(() => window.agent.query({role:'link',attributes:['onclick']}))).code, 'INVALID');
    const links = await page.evaluate(() => window.agent.query({role:'link',attributes:['href']}));
    assert.equal(links.matches[0].attributes.href, 'https://example.com/next');
    const baseline=await page.evaluate(()=>window.agent.snapshot());
    const unchanged = await page.evaluate(since => window.agent.snapshot({since}),baseline.rev);
    assert.equal(unchanged.contentSignal, state.contentSignal);
    assert.deepEqual(unchanged.delta.added, []);
    assert.doesNotMatch(unchanged.text, /^\s*\*/m);
    await page.evaluate(()=>scrollBy(0,200));
    const scrolled=await page.evaluate(since=>window.agent.snapshot({since}),unchanged.rev);
    assert.doesNotMatch(scrolled.text,/^\s*\*/m);
    await page.evaluate(() => { const b=document.createElement('button'); b.textContent='New action'; document.body.append(b); });
    const changed = await page.evaluate(since => window.agent.snapshot({since}),unchanged.rev);
    assert.match(changed.text, /\* button "New action"/);
    await page.setContent('<main>'+Array.from({length:3100},(_,i)=>`<div>Fact ${i}</div>`).join('')+'</main>');
    await page.evaluate(source);
    const large = await page.evaluate(() => window.agent.snapshot({max_chars:50000}));
    assert.equal(large.scanLimited, true);
    assert.ok(large.continuation);
    let more = large, all = '';
    for (let i=0; more.continuation && i<10; i++) {
      more = await page.evaluate(continuation => window.agent.snapshot({continuation,max_chars:50000}),more.continuation);
      all += more.text;
    }
    assert.ok(all.includes('Fact 3099'), 'continuation reaches the last fact');
    const wrong = await page.evaluate(continuation => window.agent.snapshot({continuation:{...continuation,doc:'b'.repeat(32)}}),large.continuation);
    assert.equal(wrong.error, 'STALE_CONTINUATION');
    await page.setContent(Array.from({length:8},(_,i)=>`<button>Result ${i}</button>`).join(''));
    await page.evaluate(source);
    const pageSearch=await page.evaluate(()=>window.agent.search({text:'Result',limit:2}));
    assert.ok(pageSearch.continuation,'bounded matches have a continuation');
    const pageSearchNext=await page.evaluate(continuation=>window.agent.search({text:'Result',limit:2,continuation}),pageSearch.continuation);
    assert.equal(pageSearchNext.matches[0].text,'Result 2');
    assert.equal((await page.evaluate(continuation=>window.agent.search({text:'Different',limit:2,continuation}),pageSearch.continuation)).code,'STALE_CONTINUATION');
    const pageQuery=await page.evaluate(()=>window.agent.query({role:'button',limit:2}));
    const pageQueryNext=await page.evaluate(continuation=>window.agent.query({role:'button',limit:2,continuation}),pageQuery.continuation);
    assert.equal(pageQueryNext.matches[0].name,'Result 2');
    await page.setContent('<input id="private" type="password">'+Array.from({length:8},(_,i)=>`<p>Pending ${i}</p>`).join(''));
    await page.evaluate(source);
    const privacyPage=await page.evaluate(()=>window.agent.search({text:'Pending',limit:2}));
    await page.evaluate(()=>{document.querySelector('#private').value='Pending 3';});
    const privacyResume=await page.evaluate(continuation=>window.agent.search({text:'Pending',limit:2,continuation}),privacyPage.continuation);
    assert.equal(privacyResume.code,'STALE_CONTINUATION','programmatic secrets invalidate cached reads');

    await page.setContent('<h1>Long article</h1><p>'+('ordinary text '.repeat(90))+'END_OF_ARTICLE</p><table><tr><th>Price</th><th>Stock</th></tr><tr><td>€49</td><td>2</td></tr></table>');
    await page.evaluate(source);
    let chunk=await page.evaluate(()=>window.agent.extract({max_chars:200}));
    let article=chunk.text;
    for(let i=0;chunk.continuation&&i<50;i++) {
      chunk=await page.evaluate(continuation=>window.agent.extract({max_chars:200,continuation}),chunk.continuation);
      article+=chunk.text;
    }
    assert.ok(article.includes('END_OF_ARTICLE'),'long paragraphs have a readable tail');
    assert.ok(chunk.blocks.some(block=>block.columns?.includes('Price')),'table chunks retain headers');
    await page.setContent('<div role="heading" aria-level="Infinity">Extreme heading</div>');
    await page.evaluate(source);
    const headingRead=await page.evaluate(()=>window.agent.extract());
    assert.match(headingRead.text,/Extreme heading/);

  }
  if (mode === 'bounds') {
    await page.setContent(`<div style="position:absolute;top:0;left:0;width:50px;height:100px;overflow:hidden">
      <iframe id="frame" style="position:absolute;left:30px;width:150px;height:70px;border:0"></iframe></div>
      <div id="mutations"></div>`);
    await page.evaluate(() => {
      document.querySelector('#mutations').attachShadow({mode:'open'}).innerHTML='<button>Shadow original</button>';
      document.querySelector('#frame').contentDocument.body.innerHTML='<button style="margin-left:90px">Clipped frame action</button>';
    });
    await page.evaluate(source);
    const snap = await page.evaluate(() => window.agent.snapshot());
    assert.equal(snap.nodes.find(n=>n.name==='Clipped frame action').view,'offscreen');
    await page.evaluate(() => { document.querySelector('#mutations').shadowRoot.querySelector('button').textContent='Shadow changed'; });
    const delta = await page.evaluate(since=>window.agent.snapshot({since}),snap.rev);
    assert.ok(delta.delta.updated.some(n=>n.name==='Shadow changed'));
    await page.setContent(`<button type="button" id="partial" style="position:absolute;left:0;top:0;width:100px;height:100px">Partial</button>
      <div style="position:absolute;left:35px;top:0;width:65px;height:100px;background:white;z-index:2"></div>`);
    await page.evaluate(source);
    const partial = await page.evaluate(() => {
      const s=window.agent.snapshot();return {doc:s.doc,node:s.nodes.find(n=>n.name==='Partial')};
    });
    assert.equal(partial.node.hit,'clear');
    assert.ok(partial.node.point.x<35);
    await page.evaluate(() => document.querySelector('#partial').addEventListener('mousedown',e=>window.clickedAt=e.clientX));
    const acted=await page.evaluate(input=>window.agent.act(input),{doc:partial.doc,ref:partial.node.ref,action:'click'});
    assert.equal(acted.code,'OK');
    assert.ok(await page.evaluate(()=>window.clickedAt<35));
    await page.setContent('<iframe id="scaled" style="position:absolute;left:20px;top:20px;width:100px;height:100px;border:0;transform:scale(2);transform-origin:0 0"></iframe>');
    await page.evaluate(()=>{document.querySelector('#scaled').contentDocument.body.innerHTML='<button style="position:absolute;left:10px;top:10px;width:20px;height:20px">Scaled</button>';});
    await page.evaluate(source);
    const boxes=await page.evaluate(()=>window.agent.annotations());
    assert.equal(boxes.boxes[0].x,40);
    assert.equal(boxes.boxes[0].w,40);
    await page.setContent('<div id="detached"></div>'+Array.from({length:20},(_,i)=>`<button>Owned ${i}</button>`).join(''));
    await page.evaluate(()=>{document.querySelector('#detached').attachShadow({mode:'open'}).innerHTML='<button>Shadow owner</button>';});
    await page.evaluate(source);
    await page.evaluate(()=>window.agent.snapshot());
    await page.evaluate(()=>{window.detachedRoot=document.querySelector('#detached').shadowRoot;document.querySelector('#detached').remove();});
    const retained=await page.evaluate(()=>window.agent.snapshot({max_chars:200}));
    assert.ok(retained.continuation);
    await page.evaluate(()=>window.detachedRoot.dispatchEvent(new Event('input')));
    const continued=await page.evaluate(continuation=>window.agent.snapshot({max_chars:200,continuation}),retained.continuation);
    assert.equal(continued.error,undefined,'retired roots cannot invalidate the current owner');


  }
  if (mode === 'seam') {
    await page.setContent('<button>Private module</button>');
    const module='function dispatchBrowserAction(input){return {code:"MODULE"};}';
    // Same splice as BrowserPageAgentScript.initializerSource.
    await page.evaluate(source.replace('"agent"','"moduleAgent"').replace('// __UBC_ACTION_MODULE__',module));
    assert.equal((await page.evaluate(()=>window.moduleAgent.act({}))).code,'MODULE');
    await page.evaluate(source.replace('"agent"','"readOnlyAgent"')
      .replace('// __UBC_ACTION_MODULE__',module)
      .replace('const actionsReadOnly = false;','const actionsReadOnly = true;'));
    assert.equal((await page.evaluate(()=>window.readOnlyAgent.act({}))).code,'NEEDS_USER');
    assert.equal(await page.evaluate(()=>window.dispatchBrowserAction),undefined);
  }

  if (mode === 'visibleText') {
    await page.goto('about:blank');
    await page.setContent('<style>body{margin:0}.card{height:70px}</style><main>'+Array.from({length:600},(_,i)=>`<div class="card"><span>Product ${i}</span><button>Pick product ${i}</button></div>`).join('')+'</main>');
    await page.evaluate(source);
    await page.evaluate(()=>scrollTo(0,21000));
    const s=await page.evaluate(()=>window.agent.snapshot());
    const visible=s.nodes.filter(n=>n.actionable&&n.view==='visible');
    assert.equal(visible.length,10,'the probe has ten visible controls');
    for(const node of visible)assert.ok(s.text.includes(JSON.stringify(node.name)),`${node.name} is on the first 12k text page`);
    const visibleIds=[...s.text.matchAll(/Pick product (\d+)/g)].map(m=>Number(m[1])).slice(0,10);
    assert.deepEqual(visibleIds,[...visibleIds].sort((a,b)=>a-b),'visible controls retain document order');
    // Text rank is separate from node order, including outside-main chrome.
    await page.goto('about:blank');
    await page.setContent('<header><button>Header action</button></header><main><button>Main action</button><button style="position:absolute;top:2000px">Offscreen action</button><button hidden aria-label="Hidden action">Hidden action</button></main>');
    await page.evaluate(source);
    const ranked=await page.evaluate(()=>window.agent.snapshot());
    assert.deepEqual(ranked.nodes.filter(n=>n.actionable).map(n=>n.name),['Header action','Main action','Offscreen action','Hidden action']);
    const labels=['Main action','Header action','Offscreen action','Hidden action'];
    const positions=labels.map(label=>ranked.text.indexOf(JSON.stringify(label)));
    assert.ok(positions.every(position=>position>=0));
    assert.deepEqual(positions,[...positions].sort((a,b)=>a-b),'text ranks main, other visible, offscreen, then hidden');
  }
  if (mode === 'cookieText') {
    await page.goto('about:blank');
    await page.setContent('<main>'+Array.from({length:1000},(_,i)=>`<p>Product row ${i}</p><button>Row action ${i}</button>`).join('')+'</main><aside style="position:fixed;bottom:0;left:0;background:white;z-index:10000"><button>Accept all</button></aside>');
    await page.evaluate(source);
    for(const interactive_only of [false,true]) {
      const s=await page.evaluate(interactive_only=>window.agent.snapshot({interactive_only}),interactive_only);
      assert.ok(s.nodes.some(n=>n.name==='Accept all'&&n.view==='visible'));
      assert.match(s.text,/"Accept all"/,'cookie control is on the first 12k text page');
    }
  }
  if (mode === 'continuation') {
    await page.goto('about:blank');
    await page.setContent(Array.from({length:20},(_,i)=>`<button>Paged control ${i}</button>`).join(''));
    await page.evaluate(source);
    const first=await page.evaluate(()=>window.agent.snapshot({max_chars:200}));
    assert.equal(first.isContinuation,false);
    assert.equal(first.sourceSnapshotRev,first.rev);
    let chunk=first;
    for(let i=0;i<30&&chunk.continuation;i++) {
      const offset=chunk.continuation.offset;
      chunk=await page.evaluate(continuation=>window.agent.snapshot({max_chars:200,continuation}),chunk.continuation);
      assert.equal(chunk.isContinuation,true,'cached text means no new node observation');
      assert.equal(chunk.sourceSnapshotRev,first.rev,'all text chunks point to the original nodes');
      assert.equal(chunk.offset,offset);
      assert.deepEqual(chunk.nodes,[]);
    }
    assert.equal(chunk.continuation,null);
    assert.equal(chunk.isContinuation,true,'last text page is also a continuation');
    const byOffset=await page.evaluate(()=>{const first=window.agent.snapshot({max_chars:200});return window.agent.snapshot({max_chars:200,offset:first.nextOffset});});
    assert.equal(byOffset.isContinuation,true,'numeric paging has the same marker');
    const fresh=await page.evaluate(()=>window.agent.snapshot());
    assert.equal(fresh.isContinuation,false);
    assert.equal(fresh.sourceSnapshotRev,fresh.rev);
    assert.ok(fresh.nodes.length>0);
    const changed=await page.evaluate(()=>{
      const first=window.agent.snapshot({max_chars:200});
      document.querySelector('button').textContent='Changed control';
      return window.agent.snapshot({max_chars:200,continuation:first.continuation});
    });
    assert.equal(changed.isContinuation,false,'a changed page emits a new node observation');
    assert.equal(changed.sourceSnapshotRev,changed.rev);
    assert.ok(changed.nodes.length>0);
  }

  if (mode === 'order') {
    const reset=async html=>{await page.goto('about:blank');await page.setContent(html);await page.evaluate(source);};
    const refs=s=>s.nodes.map(n=>n.ref);
    const commonOrder=(a,b)=>{const common=new Set(refs(a).filter(ref=>refs(b).includes(ref)));assert.deepEqual(refs(a).filter(ref=>common.has(ref)),refs(b).filter(ref=>common.has(ref)));};
    for(const count of [50,4000]) {
      await reset('<main>'+Array.from({length:count},(_,i)=>`<section><p>Order fact ${i}</p><div>Loose words ${i}</div><button>Order action ${i}</button></section>`).join('')+'</main>');
      for(const interactive_only of [false,true]) {
        await page.evaluate(()=>scrollTo(0,0));
        const top=await page.evaluate(interactive_only=>window.agent.snapshot({interactive_only,max_chars:50000}),interactive_only);
        const repeat=await page.evaluate(interactive_only=>window.agent.snapshot({interactive_only,max_chars:50000}),interactive_only);
        assert.deepEqual(repeat.nodes,top.nodes,'unchanged nodes and order');
        await page.evaluate(()=>scrollTo(0,document.scrollingElement.scrollHeight/2));
        const middle=await page.evaluate(interactive_only=>window.agent.snapshot({interactive_only,max_chars:50000}),interactive_only);
        commonOrder(top,middle);
        const ids=middle.nodes.filter(n=>/^Order (?:fact|action) \d+$/.test(n.name)).map(n=>Number(n.name.match(/\d+$/)[0]));
        assert.deepEqual(ids,[...ids].sort((a,b)=>a-b),'nodes use document order');
        await page.evaluate(()=>scrollTo(0,0));
        await page.waitForTimeout(30);
        const back=await page.evaluate(interactive_only=>window.agent.snapshot({interactive_only,max_chars:50000}),interactive_only);
        commonOrder(top,back);
        if(count===50){assert.deepEqual(back.nodes,top.nodes);assert.equal(back.text,top.text);assert.equal(back.contentSignal,top.contentSignal);}
      }
    }
    await reset('<main><div id="host"><button slot="action">Slot action</button></div><button>After shadow</button><iframe id="frame"></iframe></main>');
    await page.evaluate(()=>{document.querySelector('#host').attachShadow({mode:'open'}).innerHTML='<button>Before slot</button><slot name="action"></slot><button>After slot</button>';document.querySelector('#frame').contentDocument.body.innerHTML='<button>Frame action</button>';});
    let full=await page.evaluate(()=>window.agent.snapshot());
    assert.deepEqual(full.nodes.filter(n=>n.actionable).map(n=>n.name),['Before slot','Slot action','After slot','After shadow','Frame action']);
    await page.evaluate(()=>{
      const host=document.querySelector('#host');
      host.innerHTML='<button slot="last">Late slot</button><button slot="first">Early slot</button>';
      host.shadowRoot.innerHTML='<slot name="first"></slot><slot name="last"></slot>';
    });
    const reversedSlots=await page.evaluate(()=>window.agent.snapshot());
    assert.deepEqual(reversedSlots.nodes.filter(n=>n.actionable).map(n=>n.name),['Early slot','Late slot','After shadow','Frame action']);
    await page.evaluate(()=>{
      const host=document.querySelector('#host');host.innerHTML='<button slot="action">Slot action</button>';
      host.shadowRoot.innerHTML='<button>Before slot</button><slot name="action"></slot><button>After slot</button>';
    });

    full=await page.evaluate(()=>window.agent.snapshot());
    const filtered=await page.evaluate(()=>window.agent.snapshot({interactive_only:true}));
    assert.deepEqual(refs(filtered),full.nodes.filter(n=>n.actionable||n.scroll).map(n=>n.ref));
    // Use an observed structural scope, rather than inventing a ref for a wrapper.
    const scoped=await page.evaluate(scope_ref=>window.agent.snapshot({scope_ref}),full.nodes.find(n=>n.role==='main').ref);
    assert.ok(refs(scoped).every(ref=>refs(full).includes(ref)));
    await reset('<main><div id="textslot">Assigned words</div></main>');
    await page.evaluate(()=>document.querySelector('#textslot').attachShadow({mode:'open'}).innerHTML='<slot><button>Hidden fallback</button></slot>');
    const assignedText=await page.evaluate(()=>window.agent.snapshot());
    assert.match(assignedText.text,/Assigned words/);
    const assignedFiltered=await page.evaluate(()=>window.agent.snapshot({interactive_only:true}));
    assert.deepEqual(refs(assignedFiltered),assignedText.nodes.filter(n=>n.actionable||n.scroll).map(n=>n.ref),'assigned text suppresses fallback controls');
    await reset(Array.from({length:3200},(_,i)=>`<p>Chunk ${i}</p>`).join(''));
    let chunk=await page.evaluate(()=>window.agent.snapshot({max_chars:50000})), seen=new Set();
    for(let i=0;i<20;i++) {
      for(const ref of refs(chunk)){assert.ok(!seen.has(ref),'every continuation emits only new nodes');seen.add(ref);}
      if(!chunk.continuation)break;
      chunk=await page.evaluate(continuation=>window.agent.snapshot({continuation,max_chars:50000}),chunk.continuation);
    }
    assert.equal(seen.size,3201);
    await reset(Array.from({length:20},(_,i)=>`<button type="button">Paged action ${i}</button>`).join(''));
    const actions=await page.evaluate(()=>window.agent.snapshot({max_chars:200}));
    const textPage=await page.evaluate(continuation=>window.agent.snapshot({max_chars:200,continuation}),actions.continuation);
    assert.deepEqual(textPage.nodes,[],'text-only continuation has no repeated node payload');
    const action=await page.evaluate(input=>window.agent.act(input),{doc:actions.doc,ref:actions.nodes.find(n=>n.name==='Paged action 19').ref,action:'hover'});
    assert.equal(action.code,'OK','text pagination preserves the private target facts');
    assert.deepEqual(action.changedRefs,[]);

  }
  if (mode === 'modal') {
    const variants=[
      '<dialog open aria-label="Cookie notice">',
      '<div aria-modal="true" aria-label="Cookie notice">',
      '<div role="dialog" aria-label="Cookie notice">',
      '<div role="alertdialog" aria-label="Cookie notice">',
      '<aside aria-label="Cookie notice">',
    ];
    const only=variant;
    assert.ok(only===undefined||only==='shadow'||variants[Number(only)]!==undefined,`modal variant ${only} does not exist`);
    for(const [index,tag] of variants.entries()) {
      if(only!==undefined&&String(index)!==only)continue;
      await page.goto('about:blank');
      const banner=tag.replace('>',` style="position:${index===4?'sticky':'fixed'};bottom:0;left:0;width:500px;height:80px;background:white;z-index:10000">`);
      await page.setContent('<main>'+Array.from({length:4000},(_,i)=>`<p>Page row ${i}</p><button>Row action ${i}</button>`).join('')+'</main><div style="height:0">'+banner+'Cookie question <button>Accept cookies</button><button>Reject cookies</button>'+ (index===0?'</dialog>':index===4?'</aside>':'</div>')+'</div>');
      if(index===4)await page.evaluate(()=>{const el=document.querySelector('aside');el.style.top='0';el.parentElement.style.position='fixed';el.parentElement.style.top='0';});
      await page.evaluate(source);
      for(const interactive_only of [false,true]) {
        const s=await page.evaluate(interactive_only=>window.agent.snapshot({interactive_only}),interactive_only);
        assert.equal(s.scanLimited,true);assert.ok(s.nodes.length<=3000);
        for(const name of ['Accept cookies','Reject cookies'])assert.ok(s.nodes.some(n=>n.name===name&&n.view==='visible'),`${tag}: ${name} survives ${interactive_only?'interactive':'full'} cap`);
        const boxes=await page.evaluate(()=>window.agent.annotations());
        for(const name of ['Accept cookies','Reject cookies'])assert.ok(boxes.boxes.some(b=>b.ref===s.nodes.find(n=>n.name===name).ref),`${name} has an annotation`);
      }
    }
    // Reachable shadow roots have their own styles and overlay candidates.
    if(only===undefined||only==='shadow'){
    await page.goto('about:blank');await page.setContent('<p>Fact</p>'.repeat(4000)+'<div id="host" style="height:0"></div>');
    await page.evaluate(()=>document.querySelector('#host').attachShadow({mode:'open'}).innerHTML='<div role="dialog" style="position:fixed;top:0;background:white"><button>Shadow cookie</button></div>');
    await page.evaluate(source);
    assert.ok((await page.evaluate(()=>window.agent.snapshot())).nodes.some(n=>n.name==='Shadow cookie'));
    }
  }
  if (mode === 'pruning') {
    await page.goto('about:blank');
    await page.setContent('<main>'+Array.from({length:500},(_,i)=>`<div class="plain">Loose ${i}</div>`).join('')+'<button>Real action</button></main>');
    await page.evaluate(source);
    const measured=await page.evaluate(()=>{
      let rects=0;
      const original=Element.prototype.getBoundingClientRect;
      Element.prototype.getBoundingClientRect=function(){if(this.className==='plain')rects++;return original.call(this);};
      try{const s=window.agent.snapshot({interactive_only:true});return {s,rects};}
      finally{Element.prototype.getBoundingClientRect=original;}
    });
    assert.equal(measured.rects,0,'plain noncontributing children need no rectangle');
    assert.ok(measured.s.work<=503,`text nodes do not consume interactive work: ${measured.s.work}`);
    assert.deepEqual(measured.s.nodes.filter(n=>n.actionable).map(n=>n.name),['Real action']);
    await page.goto('about:blank');
    await page.setContent(Array.from({length:100},(_,i)=>`<div class="onlyControls"><span>Words ${i}</span><button>Control ${i}</button></div>`).join(''));
    await page.evaluate(source);
    const directControls=await page.evaluate(()=>{
      let outerRects=0;const original=Element.prototype.getBoundingClientRect;
      Element.prototype.getBoundingClientRect=function(){if(this.className==='onlyControls')outerRects++;return original.call(this);};
      try{const s=window.agent.snapshot({interactive_only:true});return {s,outerRects};}
      finally{Element.prototype.getBoundingClientRect=original;}
    });
    assert.equal(directControls.outerRects,0,'simple wrappers reuse their control geometry');
    assert.equal(directControls.s.nodes.filter(n=>n.actionable).length,100);
    await page.goto('about:blank');
    await page.setContent('<div style="height:50000px"></div>'+'<div></div>'.repeat(31000)+'<div><button>Wrapped viewport action</button></div>');
    await page.evaluate(source);await page.evaluate(()=>scrollTo(0,document.scrollingElement.scrollHeight));
    const wrapped=await page.evaluate(()=>window.agent.snapshot({interactive_only:true}));
    assert.equal(wrapped.scanLimited,true);
    assert.ok(wrapped.nodes.some(n=>n.name==='Wrapped viewport action'&&n.view==='visible'),'wrappers with possible controls retain visible-first selection');

  }

  if (mode === 'round4') {
    const failures=[];
    const reset=async html=>{await page.goto('about:blank');await page.setContent(html);await page.evaluate(source);};
    const only=variant;let ran=0;
    const check=async(id,run)=>{if(only!==undefined&&String(id)!==only)return;ran++;try{await run();log(`review2 item ${id}: PASS`);}catch(error){failures.push(id);log(`review2 item ${id}: FAIL ${error.message}`);}};
    await check(1,async()=>{
      await reset('<main>'+Array.from({length:600},(_,i)=>`<article><h2>Card ${i}</h2><p>Some card words ${i}</p><button>Buy ${i}</button></article>`).join('')+'</main>');
      const cdp=await page.context().newCDPSession(page);
      try {
        await page.evaluate(()=>scrollTo(0,document.scrollingElement.scrollHeight/2));
        const samples=[];
        for(const rate of [4,12]) {
          await cdp.send('Emulation.setCPUThrottlingRate',{rate});
          for(let i=0;i<3;i++) {
            const sample=await page.evaluate(()=>window.agent.snapshot({max_chars:50000}));
            assert.equal(sample.nodes.filter(n=>n.role==='button').length,600,`all 600 actions are observed at ${rate}x`);
            assert.equal(sample.scanLimited,false);
            assert.equal(sample.incomplete,false);
            samples.push(sample);
          }
        }
        assert.ok(samples.every(s=>s.contentSignal),'complete scans publish a content signal');
        assert.equal(new Set(samples.map(s=>s.contentSignal)).size,1,'unchanged content signal is stable across throttles');
        assert.ok((await page.evaluate(()=>window.agent.annotations())).boxes.length>0,'halfway viewport has annotation boxes');
      } finally {await cdp.send('Emulation.setCPUThrottlingRate',{rate:1});await cdp.detach();}
      await reset('<main>'+Array.from({length:31000},(_,i)=>`<div>Fact ${i}</div>`).join('')+'</main>');
      await page.evaluate(()=>scrollTo(0,document.scrollingElement.scrollHeight/2));
      const s=await page.evaluate(()=>window.agent.snapshot({max_chars:50000}));
      assert.equal(s.scanLimited,true);assert.ok(s.work<=30000);assert.equal(s.contentSignal,null);
      assert.ok(s.nodes.some(n=>n.view==='visible' && n.name.startsWith('Fact')),'work cap retains viewport content');
      await reset('<div style="height:50000px"></div>'+'<div></div>'.repeat(31000)+'<button>Viewport action</button>');
      await page.evaluate(()=>scrollTo(0,document.scrollingElement.scrollHeight));
      const work=await page.evaluate(()=>window.agent.snapshot({interactive_only:true}));
      assert.equal(work.scanLimited,true);assert.equal(work.work,30000);
      assert.ok(work.nodes.some(n=>n.name==='Viewport action' && n.view==='visible'),'viewport action precedes the work cap');

    });
    await check(2,async()=>{
      await reset('<button type="button">Action</button>');
      // Let injection settle. The new wait must start its own quiet window.
      await page.waitForTimeout(450);
      const waited=await page.evaluate(async()=>{
        setTimeout(()=>{const p=document.createElement('p');p.textContent='Delayed action result';document.body.append(p);},150);
        const start=performance.now();await window.agent.waitStable();return {ms:performance.now()-start,s:window.agent.snapshot()};
      });
      assert.ok(waited.ms>=400,'wait always watches a fresh quiet window');
      assert.match(waited.s.text,/Delayed action result/);
    });
    await check(3,async()=>{
      await reset(Array.from({length:45},(_,i)=>`<p>Fact ${i}</p><button type="button">Hover ${i}</button>`).join('')+'<input type="checkbox" aria-label="Lower toggle">');
      for(const interactive_only of [false,true]) {
        const s=await page.evaluate(interactive_only=>window.agent.snapshot({interactive_only}),interactive_only);
        const toggle=s.nodes.find(n=>n.name==='Lower toggle');
        const a=await page.evaluate(input=>window.agent.act(input),{doc:s.doc,ref:toggle.ref,action:'check',checked:!toggle.checked});
        assert.deepEqual(a.changedRefs,[toggle.ref],'only the changed lower control is reported');
        const fresh=await page.evaluate(()=>window.agent.snapshot());
        const hover=await page.evaluate(input=>window.agent.act(input),{doc:fresh.doc,ref:fresh.nodes.find(n=>n.name==='Hover 30').ref,action:'hover'});
        assert.deepEqual(hover.changedRefs,[],'no-op hover has no meaningful changes');
      }
    });
    await check(4,async()=>{
      await reset('<div>Plain text target</div>');
      const s=await page.evaluate(()=>window.agent.snapshot());
      const match=(await page.evaluate(()=>window.agent.search({text:'Plain text target'}))).matches[0];
      const effect=await page.evaluate(input=>window.agent.classifyEffect(input),{ref:match.ref,action:'click'});
      assert.equal(effect.code,'STALE_REF');
      for(const action of ['click','scrollIntoView'])assert.equal((await page.evaluate(input=>window.agent.act(input),{doc:s.doc,ref:match.ref,action})).code,'STALE_REF');
    });
    await check(6,async()=>{
      await reset('<input id="hidden" type="checkbox" style="opacity:0" checked><label for="hidden">Accept terms</label><input id="visible" type="checkbox"><label for="visible">Visible terms</label>');
      const s=await page.evaluate(()=>window.agent.snapshot());
      const label=s.nodes.find(n=>n.name==='Accept terms' && n.view==='visible');
      assert.equal(label.role,'checkbox');assert.equal(label.checked,true);
      assert.equal(s.nodes.filter(n=>n.name==='Accept terms').length,1);
      assert.equal(s.text.split('Visible terms').length-1,1);
    });
    await check(7,async()=>{
      const keys=['token','code','key','sig','signature','auth','session','sessionid','access_token','id_token','refresh_token','password','pass','otp','api_key','apikey','ToKeN'];
      await reset(`<a href="https://example.com/reset?size=1&size=2&${keys.map(key=>key+'=private-link-value').join('&')}">Reset</a>`);
      const q=await page.evaluate(()=>window.agent.query({role:'link',attributes:['href']}));
      assert.equal(q.matches[0].attributes.href,'https://example.com/reset?size=1&size=2');
      assert.doesNotMatch(JSON.stringify(await page.evaluate(()=>window.agent.extract())),/private-link-value/);
    });
    await check(8,async()=>{
      await reset('<input type="password" value="private-option"><select aria-label="Size">'+['A','private-option','C','D','E'].map(x=>`<option>${x}</option>`).join('')+'</select><select autocomplete="cc-exp-month"><option>private-expiry</option></select>');
      const s=await page.evaluate(()=>window.agent.snapshot());
      const select=s.nodes.find(n=>n.name==='Size');assert.equal(select.optionsCount,5);assert.equal(select.options.length,4);
      assert.match(s.text,/optionsCount=5/);assert.doesNotMatch(JSON.stringify(s),/private-option|private-expiry/);
    });
    assert.ok(only===undefined||ran===1,`round4 item ${only} does not exist`);
    assert.deepEqual(failures,[],'round4 review items still fail');
  }

  if (mode === 'timing') {
    const basePath=process.env.UNBOUND_PAGE_AGENT_BASE_SOURCE;
    assert.ok(basePath,'set UNBOUND_PAGE_AGENT_BASE_SOURCE to the immutable baseline Dart source');
    // Measure the exact production scripts: 3,000 nodes, 30,000 work units,
    // and the default 12,000 text characters. Cuts and node counts are facts.
    const base=readFileSync(basePath,'utf8')
      .split("const browserPageAgentSource = r'''\n")[1].split("\n''';")[0].replace('__UBC_AGENT_KEY__','"baseAgent"');
    const fullSource=source;
    const shapes = [
      ['600 cards', '<main><ul>'+Array.from({length:600},(_,i)=>`<li><h2>Card ${i}</h2><p>Some card words ${i}</p><a href="#card${i}">Details ${i}</a><button>Buy ${i}</button></li>`).join('')+'</ul></main>'],
      ['nested lists', '<main>'+Array.from({length:300},(_,i)=>`<ul><li><ul><li>First ${i}</li><li>Second ${i}</li><li>Third ${i}</li><li>Fourth ${i}</li></ul></li></ul>`).join('')+'</main>'],
      ['4000 rows', '<main>'+Array.from({length:4000},(_,i)=>`<div><span>Row ${i}</span><button>Pick ${i}</button></div>`).join('')+'</main>'],
      ['300 custom cards', '<main>'+Array.from({length:300},(_,i)=>`<x-card><div>Card ${i}</div><div>Card words ${i}</div><button>Buy ${i}</button></x-card>`).join('')+'</main>'],
    ];
    const cdp=await page.context().newCDPSession(page);
    log('PRODUCTION limits; five-sample medians; cut=text or scan cap, scan=node/work cap');
    log('Shapes: cards=600 list items with heading, paragraph, link and button; nested=300 seven-element lists with no controls; rows=4,000 span/button rows; custom=300 x-cards with two text divs and a button.');
    log('CPU | shape | full base/new ms (nodes; cut/scan) | interactive base/new ms (nodes; cut/scan) | waitStable base/new ms');
    const failures=[];
    const counts=new Map();
    try {
      for(const rate of [1,4]) {
        await cdp.send('Emulation.setCPUThrottlingRate',{rate});
        for (const [shape,html] of shapes) {
          await page.goto('about:blank');await page.setContent(html);await page.evaluate(base);await page.evaluate(fullSource);
          const times={},nodes={};
          for (const method of ['full','interactive','waitStable']) {
            const samples={baseAgent:[],agent:[]};
            // Alternate order to share warm-up and machine drift fairly.
            for(let i=0;i<5;i++)for(const key of (i%2 ? ['agent','baseAgent'] : ['baseAgent','agent'])) {
              const measured=await page.evaluate(async({key,method})=>{
                const start=performance.now();
                const s=method==='waitStable' ? await window[key].waitStable() : window[key].snapshot({interactive_only:method==='interactive',max_chars:12000});
                const ms=performance.now()-start;
                return method==='waitStable' ? {ms} : {ms,count:s.nodes.length,truncated:s.truncated,scanLimited:s.scanLimited,
                  actions:s.nodes.filter(n=>n.role==='button').length,
                  comparable:s.nodes.filter(n=>n.role!=='text' && !(n.role==='generic' && n.scroll)).length};
              },{key,method});
              samples[key].push(measured.ms);
              if(method!=='waitStable') {
                const identity=`${shape}/${key}/${method}`;
                if(counts.has(identity))assert.equal(measured.count,counts.get(identity),'node counts stay fixed across samples and CPU rates');
                else counts.set(identity,measured.count);
                counts.set(`${identity}/cut`,!!measured.truncated);
                counts.set(`${identity}/scan`,!!measured.scanLimited);
                nodes[`${method}/${key}`]=measured.count;
              }
            }
            for(const key of ['baseAgent','agent'])times[`${method}/${key}`]=samples[key].sort((a,b)=>a-b)[2];
          }
          const cell=method=>['baseAgent','agent'].map(key=>`${times[`${method}/${key}`].toFixed(1)} (${nodes[`${method}/${key}`]}; ${counts.get(`${shape}/${key}/${method}/cut`)}/${counts.get(`${shape}/${key}/${method}/scan`)})`).join(' / ');
          log(`${rate}x | ${shape} | ${cell('full')} | ${cell('interactive')} | ${times['waitStable/baseAgent'].toFixed(1)} / ${times['waitStable/agent'].toFixed(1)}`);
          if(times['interactive/agent']>times['interactive/baseAgent']*1.1)failures.push(`${rate}x ${shape}`);
        }
      }
    } finally {await cdp.send('Emulation.setCPUThrottlingRate',{rate:1});await cdp.detach();}
    assert.deepEqual(failures,[],'production interactive snapshot exceeds base +10%');
  }


  if (mode === 'sensitivity') {
    const dart=readFileSync('lib/services/agent/browser/browser_field_sensitivity.dart','utf8');
    const rules=[['_credentialTerms','credential'],['_paymentTerms','payment'],['_oneTimeCodeTerms','otp'],['_governmentIdTerms','government_id'],['_personalTerms','personal'],['_personalAutocomplete','personal']];
    const fields=[];
    for(const [name,kind] of rules) {
      const block=dart.split(`const ${name} = `)[1].split(';')[0];
      for(const match of block.matchAll(/'([^']+)'/g))fields.push({signal:match[1],kind,auto:name==='_personalAutocomplete'});
    }
    await page.goto('about:blank');
    await page.setContent(fields.map((f,i)=>`<input id="field${i}" ${f.auto ? 'autocomplete' : 'aria-label'}="${f.signal}" value="sensitive-value-${i}">`).join(''));
    await page.evaluate(source);
    const actual=await page.evaluate(()=>window.agent.snapshot({max_chars:50000}));
    for(let i=0;i<fields.length;i++) {
      const ref=await page.evaluate(i=>window.agent.query({selector:'#field'+i}),i);
      assert.equal(ref.matches.length,0,fields[i].signal+' is excluded from query');
      assert.equal(actual.nodes.filter(n=>n.role==='textbox')[i].sensitive,fields[i].kind,fields[i].signal);
    }
    assert.doesNotMatch(JSON.stringify(actual),/sensitive-value-/);
  }
  if (mode === 'polish') {
    await page.goto('about:blank');
    await page.setContent(`<input required aria-label="Untouched"><input type="checkbox" checked aria-checked="true" aria-label="Check">
      <select aria-label="Choice"><option>Alpha</option><option>Beta</option></select>
      <button aria-description='quoted" checked=true disabled=true'>Button</button>
      <input aria-label="Public" placeholder='hint" disabled=true' value='value" checked=true'>
      <div role="checkbox" aria-checked="true">Custom check</div><div role="radio">Custom radio</div>
      <div role="switch">Custom switch</div><div role="treeitem">Tree item</div><div role="gridcell">Grid cell</div>
      <div role="menuitemcheckbox">Menu check</div><div role="slider" aria-valuenow="42" aria-valuetext="Middle" aria-current="step">Range</div>
      <a href="https://example.com/item?id=7#part">Item</a>
      <img src="https://example.com/thumb?size=1#part"><img src="https://example.com/thumb?size=2"><img src="https://example.com/thumb?size=1#other">
      <div style="height:2000px"></div>`);
    await page.evaluate(()=>{window.dispatchBrowserAction=()=>({code:'PAGE_HIJACK'});});
    await page.evaluate(source);
    const s=await page.evaluate(()=>window.agent.snapshot({max_chars:50000}));
    const field=s.nodes.find(n=>n.name==='Untouched');assert.equal(field.invalid,undefined);
    assert.equal(s.nodes.some(n=>n.role==='option'),false);assert.equal(s.nodes.find(n=>n.role==='combobox').options.length,2);
    assert.equal(s.nodes.find(n=>n.name==='Check').checkedState,undefined);
    assert.match(s.text,/description="quoted\\" checked=true disabled=true"/);
    assert.match(s.text,/hint="hint\\" disabled=true"/);assert.match(s.text,/value="value\\" checked=true"/);
    for(const name of ['Custom check','Custom radio','Custom switch','Tree item','Grid cell','Menu check'])assert.ok(s.nodes.some(n=>n.name===name));
    const slider=s.nodes.find(n=>n.role==='slider');assert.equal(slider.valuenow,'42');assert.equal(slider.valuetext,'Middle');assert.equal(slider.current,'step');
    assert.equal(s.nodes.find(n=>n.name==='Button').depth,0,'page scroll root adds no indentation');
    const images=await page.evaluate(()=>window.agent.getImages());assert.equal(images.length,2);assert.equal(images[0].src,'https://example.com/thumb?size=1');
    const q=await page.evaluate(()=>window.agent.query({role:'link',attributes:['href']}));assert.equal(q.matches[0].attributes.href,'https://example.com/item?id=7');
    const linkRead=await page.evaluate(()=>window.agent.extract());assert.match(linkRead.text,/https:\/\/example.com\/item\?id=7/);
    const querySelect=await page.evaluate(()=>window.agent.query({tag:'select'}));assert.equal(querySelect.matches[0].options.length,2);
    await page.evaluate(()=>document.querySelector('select').focus());const focused=await page.evaluate(()=>window.agent.snapshot());assert.equal(focused.nodes.find(n=>n.role==='combobox').options.length,2);
    const action=await page.evaluate(input=>window.agent.act(input),{doc:s.doc,ref:s.nodes.find(n=>n.name==='Button').ref,action:'hover'});assert.equal(action.code,'OK');
  }
  if (mode === 'rework' || mode === 'table') {
    const failures=[];
    const reset=async html=>{await page.goto('about:blank');await page.setContent(html);await page.evaluate(source);};
    const check=async (id,run)=>{if(mode==='table' && id!==11)return;try{await run();log(`blocker ${id}: PASS`);}catch(error){failures.push(id);log(`blocker ${id}: FAIL ${error.message}`);}};
    await check(1,async()=>{
      await reset('<input type="password" value="large-secret"><p>large-secret reflected</p>'+ '<span></span>'.repeat(21000)+'<button>Still here</button>');
      let s=await page.evaluate(()=>window.agent.snapshot({interactive_only:true}));
      assert.ok(s.nodes.length,'large page retains fields rather than going blank');
      const names=[];
      for(let i=0;i<10;i++) {
        names.push(...s.nodes.map(n=>n.name));assert.doesNotMatch(JSON.stringify(s),/large-secret/);
        if(!s.continuation)break;
        s=await page.evaluate(continuation=>window.agent.snapshot({interactive_only:true,continuation}),s.continuation);
      }
      assert.ok(names.includes('Still here'));
      let found=await page.evaluate(()=>window.agent.search({text:'Still here'}));
      for(let i=0;!found.matches.length && found.continuation && i<10;i++)found=await page.evaluate(continuation=>window.agent.search({text:'Still here',continuation}),found.continuation);
      assert.ok(found.matches.length);
    });
    await check(2,async()=>{
      await reset('<div id="ticker">Tick</div>'+Array.from({length:50},(_,i)=>`<button>Page ${i}</button>`).join(''));
      const s=await page.evaluate(()=>window.agent.snapshot({max_chars:200}));
      await page.evaluate(()=>{document.querySelector('#ticker').textContent='Tock';});
      await page.evaluate(()=>window.agent.search({text:'Page'}));
      const next=await page.evaluate(offset=>window.agent.snapshot({offset,max_chars:200}),s.nextOffset);
      assert.equal(next.error,undefined);assert.equal(next.pageChanged,true);
      const more=await page.evaluate(continuation=>window.agent.snapshot({continuation,max_chars:200}),s.continuation);
      assert.equal(more.error,undefined);assert.equal(more.pageChanged,true);
    });
    await check(5,async()=>{
      await reset('<main>Main words <span>From <span>$19</span>/mo</span> billed <b>monthly</b>.<dialog open>Delete this file?</dialog><ul><li>Outer<ul><li>Nested A</li><li>Nested B</li></ul>tail</li></ul><table><tr><td>Before<table><tr><td>Inner cell</td></tr></table>After</td></tr></table></main>');
      const s=await page.evaluate(()=>window.agent.snapshot({max_chars:50000}));
      for(const text of ['Main words','From $19/mo billed monthly.','Delete this file?','Nested A','Nested B','Inner cell','After'])assert.ok(s.text.includes(text),text);
      assert.equal(s.text.split('Nested A').length-1,1);
      const extracted=await page.evaluate(()=>window.agent.extract());
      assert.equal(extracted.text.split('Nested A').length-1,1,'extract keeps nested text once');
      assert.equal((await page.evaluate(()=>window.agent.search({text:'Nested A'}))).matches.length,1);
    });
    await check(6,async()=>{
      await reset('<input id="c" type="checkbox" style="opacity:0"><label for="c">Hidden toggle</label>');
      const s=await page.evaluate(()=>window.agent.snapshot());const label=s.nodes.find(n=>n.name==='Hidden toggle'&&n.view==='visible'&&n.actionable);
      assert.ok(label);assert.equal(label.checked,false);
      const a=await page.evaluate(input=>window.agent.act(input),{doc:s.doc,ref:label.ref,action:'check',checked:true});
      assert.equal(a.code,'OK');assert.equal(await page.evaluate(()=>document.querySelector('#c').checked),true);
    });
    await check(7,async()=>{
      await reset('<input aria-label="First name" value="a"><p>banana apple</p><input type="password" value="xy"><p>xy alone, xylophone</p>');
      const s=await page.evaluate(()=>window.agent.snapshot());assert.match(s.text,/banana apple/);assert.doesNotMatch(s.text,/xy alone/);assert.match(s.text,/xylophone/);
    });
    await check(8,async()=>{
      for(const auto of ['given-name','family-name','name','bday-year','nickname','organization','country','tel-national']) {
        await reset(`<input autocomplete="${auto}" value="private-personal"><p>ordinary page</p>`);
        const s=await page.evaluate(()=>window.agent.search({text:'private-personal'}));assert.equal(s.matches.length,0,auto);
      }
      await reset('<select autocomplete="cc-exp-month"><option>private-expiry</option></select>');
      const s=await page.evaluate(()=>window.agent.snapshot());assert.doesNotMatch(JSON.stringify(s),/private-expiry/);
    });
    await check(9,async()=>{
      await reset(Array.from({length:1500},(_,i)=>`<p>Unique ${i}</p>`).join(''));
      let r=await page.evaluate(()=>window.agent.extract({max_chars:1000}));const all=[];
      for(let i=0;i<100;i++){all.push(...r.text.matchAll(/Unique (\d+)/g));if(!r.continuation)break;r=await page.evaluate(continuation=>window.agent.extract({max_chars:1000,continuation}),r.continuation);}
      assert.equal(all.length,1500);assert.equal(new Set(all.map(m=>m[1])).size,1500);
      let m=await page.evaluate(()=>window.agent.search({text:'Unique',limit:100}));const refs=[];
      for(let i=0;i<100;i++){refs.push(...m.matches.map(x=>x.ref));if(!m.continuation)break;m=await page.evaluate(continuation=>window.agent.search({text:'Unique',limit:100,continuation}),m.continuation);}
      assert.equal(refs.length,1500);assert.equal(new Set(refs).size,1500);
      await reset(Array.from({length:3200},(_,i)=>`<p>Live unique ${i}</p>`).join(''));
      let live=await page.evaluate(()=>window.agent.extract({max_chars:100000}));const liveTexts=[live.text];
      await page.evaluate(()=>{const p=document.createElement('p');p.textContent='Live unique 3200';document.body.append(p);});
      for(let i=0;live.continuation && i<50;i++) {
        live=await page.evaluate(continuation=>window.agent.extract({max_chars:100000,continuation}),live.continuation);liveTexts.push(live.text);
      }
      const ids=[...liveTexts.join('\n').matchAll(/Live unique (\d+)/g)].map(m=>m[1]);
      assert.equal(ids.length,3201);assert.equal(new Set(ids).size,3201);

    });
    await check(10,async()=>{
      await reset('<div style="height:2000px"></div><p>'+ 'Long prefix '.repeat(50)+'mid-paragraph needle</p>');
      assert.equal((await page.evaluate(()=>window.agent.search({text:'mid-paragraph needle'}))).matches.length,1);
      assert.equal((await page.evaluate(()=>window.agent.query({tag:'p'}))).matches.length,1);
    });
    await check(11,async()=>{
      await reset('<h1>Table</h1><table><tr>'+Array.from({length:10},(_,i)=>`<th>Column ${i}</th>`).join('')+'</tr>'+Array.from({length:300},(_,i)=>'<tr>'+Array.from({length:10},(_,j)=>`<td>${i}:${j}</td>`).join('')+'</tr>').join('')+'</table>');
      const r=await page.evaluate(()=>window.agent.extract({max_chars:100000}));
      assert.ok(r.blocks.length<=1000);assert.ok(JSON.stringify(r).length<200000);
      if(mode==='table')log('TABLE_JSON:'+JSON.stringify(r));
      const text=[];let next=r;
      for(let i=0;i<30;i++){text.push(next.text);if(mode==='table' && next!==r)log('TABLE_JSON:'+JSON.stringify(next));if(!next.continuation)break;next=await page.evaluate(continuation=>window.agent.extract({max_chars:100000,continuation}),next.continuation);}
      assert.match(text.join('\n'),/299:9/);
    });
    await check(12,async()=>{
      await reset('<main>'+Array.from({length:300},(_,i)=>`<x-card><div>Card ${i}</div><button>Buy ${i}</button></x-card>`).join('')+'</main>');
      const s=await page.evaluate(()=>window.agent.snapshot({max_chars:50000}));assert.doesNotMatch(s.text,/opaque shadow/);assert.ok(s.nodes.length<=602,s.nodes.length);
    });
    await check(13,async()=>{
      await reset('<button type="button" id="change" aria-pressed="false">Toggle</button><div style="height:2500px"></div><button>End</button>');
      await page.evaluate(()=>document.querySelector('#change').onclick=function(){this.setAttribute('aria-pressed','true');});
      const s=await page.evaluate(()=>window.agent.snapshot());await page.evaluate(()=>scrollTo(0,200));
      const n=await page.evaluate(since=>window.agent.snapshot({since}),s.rev);assert.doesNotMatch(n.text,/^\s*\*/m);
      const a=await page.evaluate(input=>window.agent.act(input),{doc:s.doc,ref:s.nodes.find(n=>n.name==='Toggle').ref,action:'click'});
      assert.ok(a.changedRefs.includes(s.nodes.find(n=>n.name==='Toggle').ref));
    });
    if(mode==='rework') {
      await reset('<input type="password" value="long-secret-'+ 'x'.repeat(18000)+'"><p>long-secret-'+ 'x'.repeat(18000)+'</p>'+Array.from({length:1001},(_,i)=>`<input type="password" value="private-${i}">`).join('')+'<p>private-1000</p>');
      const overflow=await page.evaluate(()=>window.agent.snapshot({max_chars:50000}));
      assert.doesNotMatch(JSON.stringify(overflow),/long-secret-|private-1000/);
    }
    assert.deepEqual(failures,[],'blockers still fail');
  }

  log(`page understanding ${mode}: PASS`);
}
