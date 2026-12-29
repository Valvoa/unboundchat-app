// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { webcrypto } from 'node:crypto';
import vm from 'node:vm';

// A deterministic single-form DOM. No browser, network or downloaded packages.
// Runs the exact shipped script; FormData visits are counted, not estimated.
const actions = readFileSync(process.env.UBC_ACTION_SOURCE || 'lib/services/agent/browser/browser_page_action_script.dart', 'utf8')
  .split("const browserPageActionSource = r'''\n")[1].split("\n''';")[0];
const source = readFileSync('lib/services/agent/browser/browser_page_agent_script.dart', 'utf8')
  .split("const browserPageAgentSource = r'''\n")[1].split("\n''';")[0]
  .replace('// __UBC_ACTION_MODULE__', actions)
  .replace('__UBC_AGENT_KEY__', '"agent"');

if (process.argv[2] === 'native-dispatch') {
  // Run the exact Kotlin-generated expression, including its native completion
  // value. The native receiver must acknowledge dispatch only; the awaited
  // page result has its own retained reply owner.
  const native = readFileSync('android/app/src/main/kotlin/com/marko/unboundchat/browser/AndroidBrowserActionChannel.kt', 'utf8');
  const line = native.split('val script = "')[1].split('"\n')[0];
  const script = line.replace('$expression', 'window.agent.snapshot({})')
    .replaceAll('$listener', 'listener')
    .replaceAll('${JSONObject.quote(owner.id)}', '"operation"')
    .replaceAll('${JSONObject.quote(currentDoc)}', '"document"');
  for (const rejected of [false, true]) {
    const replies = [];
    const context = vm.createContext({
      window: {agent: {snapshot: () => {
        if (rejected) throw Error('PRIVATE_PAGE_TEXT');
        return {doc:'document', nodes:[]};
      }}}, listener: {postMessage: value => replies.push(JSON.parse(value))},
    });
    const dispatchResult = vm.runInContext(script, context);
    assert.equal(dispatchResult, undefined, 'do not return a Promise to the native result serializer');
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(replies.length, 1);
    assert.equal(replies[0].id, 'operation');
    assert.equal(replies[0].doc, 'document');
    assert.equal(replies[0].error, rejected ? true : undefined);
    assert.ok(!JSON.stringify(replies).includes('PRIVATE_PAGE_TEXT'));
  }
  // Exercise the actual native-generated callback too. A script execution
  // acknowledgement must never be mistaken for this guarded input receipt.
  const expand = code => code.replaceAll('$listener', 'listener')
    .replaceAll('${JSONObject.quote(owner.id)}', '"operation"')
    .replaceAll('${JSONObject.quote(currentDoc)}', '"document"')
    .replaceAll('${JSONObject.quote(key)}', '"agent"')
    .replaceAll('${owner.sequence}', '7');
  const receipt = expand(native.match(/val inputReceipt = "(.*)"/)[1]);
  const expression = expand(native.match(/"(window\[.*\]\.act\(Object.assign\(.*)"/)[1])
    .replace('$args', '{}').replace('$inputReceipt', receipt);
  const replies = [];
  vm.runInNewContext(script.replace('window.agent.snapshot({})', expression), {
    window: {agent: {act(input) { input.nativeDispatch(); return {code:'OK'}; }}},
    listener: {postMessage: value => replies.push(JSON.parse(value))},
  });
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(replies.length, 2);
  assert.equal(replies[0].kind, 'input');
  assert.equal(replies[0].id, 'operation');
  assert.equal(replies[0].doc, 'document');
  assert.equal(replies[0].sequence, 7);
  assert.equal(replies[1].result.code, 'OK');
  assert.match(native, /fun executionFailureCode\(\) = if \(method == "act"\) "browser_native_action_unknown" else "browser_native_failure"/);
  assert.equal((native.match(/\bfinishError\(\s*(?:\w+\.)?executionFailureCode\(\)/g) || []).length, 3);
  assert.match(native, /if \(data.has\("error"\)\) owner.finishError\(owner.executionFailureCode\(\), nativeReason = "promise_rejected"\)/);
  assert.match(native, /override fun onError\(error: JavaScriptExecutionException\) \{ owner.finishError\(owner.executionFailureCode\(\), nativeReason = "execution_callback"\) \}/);
  assert.match(native, /\} catch \(error: Exception\) \{\s*owner.finishError\(owner.executionFailureCode\(\), nativeReason = "execution_throw"\)/);
  console.log('Native dispatch: all checks passed');
  process.exit(0);
}

function fixture({ native = true, readOnly = false, size = 1000, clockStep = 0.01, readyState = 'complete', httpbin = false, userInvalid = true } = {}) {
  let clock = 0, scrollTop = 0, formReads = 0, submits = 0, clicks = 0;
  const formEvents = [];
  const document = { getElementById: () => null, readyState };
  const matches = (node, selector) => selector.split(',').some(part => {
    const match = /^([\w-]+|\*)?(?:\[([\w-]+)\])?$/.exec(part.trim());
    return match && (!match[1] || match[1] === '*' || node.localName === match[1]) &&
      (!match[2] || node.hasAttribute(match[2]));
  });
  class Element {
    constructor(tag, name = '') {
      Object.assign(this, { localName: tag, children: [], parentElement: null,
        ownerDocument: document, nodeType: 1, isConnected: true, name,
        labels: name ? [{ textContent: name }] : [], textContent: name,
        tabIndex: -1, type: tag === 'input' ? 'text' : 'button',
        autocomplete: '', scrollHeight: 100, clientHeight: 100, attrs: {},
        action: 'https://example.com/pay', enctype: 'application/x-www-form-urlencoded' });
      this.value = '';
    }
    get value() { return this.storedValue; }
    set value(value) { this.storedValue = value; }
    matches(selector) {
      if (selector === ':user-invalid') {
        if (userInvalid !== true) throw new SyntaxError('Unsupported selector');
        return !!this.userInvalid;
      }
      return matches(this, selector);
    }
    getAttribute(name) { return this.attrs[name] ?? null; }
    hasAttribute(name) { return name in this.attrs; }
    querySelectorAll(selector) {
      const found = [];
      for (const child of this.children) {
        if (matches(child, selector)) found.push(child);
        found.push(...child.querySelectorAll(selector));
      }
      return found;
    }
    querySelector(selector) { return this.querySelectorAll(selector)[0] ?? null; }
    getRootNode() { return document; }
    closest(selector) { return selector === 'form' ? this.form ?? null : null; }
    getBoundingClientRect() {
      const top = this.layoutTop === undefined ? 0 : this.layoutTop - scrollTop;
      const height = this.layoutTop === undefined ? 915 : 50;
      return { left: 0, top, right: 100, bottom: top + height, width: 100, height };
    }
    contains(node) {
      for (; node; node = node.parentElement) if (node === this) return true;
      return false;
    }
    focus() {
      if (document.activeElement !== this) document.activeElement?.blur();
      document.activeElement = this;
    }
    blur() {}
    dispatchEvent(event) {
      formEvents.push(event.type);
      if (event.type === 'formdata') this.onFormData?.();
      if (event.type === 'click') this.click();
      return true;
    }
    scrollIntoView() { scrollTop = Math.max(0, (this.layoutTop ?? 0) - 400); }
    scrollBy() {}
    click() { clicks++; }
    requestSubmit() { submits++; }
  }
  const body = new Element('body'), form = new Element('form');
  form.attrs.method = 'post';
  body.children = [form]; form.parentElement = body;
  const inputs = Array.from({ length: size }, (_, i) => new Element('input', `Field ${i}`));
  inputs[0].autocomplete = 'cc-number';
  inputs[1].labels = [{ textContent: 'Street address' }];
  const buy = new Element('button', 'Buy now');
  if (httpbin) {
    const html = readFileSync('test/unit/services/agent/browser/android_httpbin_form_fixture.html','utf8');
    const controls = [...html.matchAll(/<(input|textarea)\b([^>]*)>/g)];
    inputs.splice(0, inputs.length, ...controls.map(([, tag, attrs]) => {
      const field = new Element(tag, /name="([^"]*)"/.exec(attrs)?.[1] || '');
      field.type = /type="([^"]*)"/.exec(attrs)?.[1] || 'text';
      field.labels = [{textContent: field.name}];
      return field;
    }));
    assert.equal(inputs.length, 9);
    form.action = 'https://httpbin.org/post';
    buy.type = 'submit'; buy.textContent = 'Submit order';
  }
  form.children = [...inputs, buy]; form.elements = [...inputs, buy];
  for (const [index, node] of form.children.entries()) {
    node.form = form; node.parentElement = form; node.layoutTop = index * 50;
  }
  document.body = document.documentElement = document.scrollingElement = body;
  document.querySelectorAll = selector => [
    ...(matches(body, selector) ? [body] : []), ...body.querySelectorAll(selector),
  ];
  document.querySelector = selector => document.querySelectorAll(selector)[0] ?? null;
  document.activeElement = inputs[1];
  document.title = 'Large checkout form';
  // Hit testing uses the layout, even when the production script caches rects.
  document.elementFromPoint = (x, y) => x >= 0 && x < 100 && y >= 0 && y < 915
    ? form.children[Math.floor((y + scrollTop) / 50)] ?? body : null;
  const window = { innerWidth: 412, innerHeight: 915, addEventListener() {} };
  if (userInvalid !== null) window.CSS = { supports: query => query === 'selector(:user-invalid)' && userInvalid };
  document.defaultView = window;
  class FormData {
    constructor(form, submitter) {
      formReads++; this.form = form; this.submitter = submitter;
      // Browsers synchronously fire formdata from the FormData constructor.
      if (httpbin) form.dispatchEvent({type:'formdata'});
    }
    *entries() {
      for (const node of this.form.elements) {
        if (node.localName === 'input' || node === this.submitter) yield [node.name, node.value];
      }
    }
  }
  const context = vm.createContext({ window, document, crypto: webcrypto, FormData,
    location: { href: 'https://example.com/checkout' }, URL, WeakRef,
    btoa: value => Buffer.from(value, 'binary').toString('base64'),
    performance: { now: () => clock += clockStep },
    MutationObserver: class { observe() {} },
    requestAnimationFrame: callback => { clock += 16; callback(); },
    // Waiting advances time; reading the clock does not spend the scan budget.
    setTimeout: (callback, delay = 0) => setTimeout(() => { clock += delay; callback(); }, 0),
    clearTimeout,
    innerWidth: 412, innerHeight: 915, devicePixelRatio: 1, scrollX: 0, scrollY: 0,
    getComputedStyle: () => ({ display: 'block', visibility: 'visible', opacity: '1', cursor: 'auto', overflowY: 'hidden' }),
    HTMLInputElement: Element, HTMLTextAreaElement: Element,
    InputEvent: class {constructor(type,options){this.type=type;Object.assign(this,options);}}, Event: class {constructor(type){this.type=type;}}, KeyboardEvent: class {constructor(type,options){this.type=type;Object.assign(this,options);}}, PointerEvent: class {constructor(type,options){this.type=type;Object.assign(this,options);}},
    MouseEvent: class {constructor(type,options){this.type=type;Object.assign(this,options);}},
  });
  vm.runInContext(source.replace('const nativeBoundary = false;', `const nativeBoundary = ${native};`)
    .replace('const actionsReadOnly = false;', `const actionsReadOnly = ${readOnly};`), context);
  return { agent: window.agent, document, inputs, buy, form, formEvents,
    snapshotWithinDeadline: () => vm.runInContext('window.agent.snapshot()', context, {timeout:1000}), get formReads() { return formReads; },
    get clock() { return clock; }, get submits() { return submits; }, get clicks() { return clicks; } };
}

if (process.argv[2] === 'input-receipts') {
  for (const native of [false, true]) {
    for (const action of ['click','press','fill','type','hover','scrollIntoView']) {
      const page=fixture({size:3,native});
      page.form.attrs.method='get';
      const snap=page.agent.snapshot();
      const node=snap.nodes.find(n=>n.name===(['fill','type'].includes(action)?'Field 2':'Buy now'));
      let receipts=0;
      const result=await page.agent.act({doc:snap.doc,ref:node.ref,action,key:'Enter',text:'abc',
        nativeSequence:1,nativeFence:{node},nativeDispatch:()=>receipts++});
      if(action!=='scrollIntoView')assert.equal(result.code,'OK', action);
      assert.equal(receipts,native && ['click','press','fill','type'].includes(action)?1:0,action);
    }
    for (const refusal of ['stale','sensitive','changed-after-focus','covered','hidden','cancelled-input','partial-type']) {
      const page=fixture({size:3,native});
      const snap=page.agent.snapshot();
      const node=snap.nodes.find(n=>n.name==='Field 2');
      const el=page.inputs[2];
      let receipts=0,typed=0;
      const original=el.dispatchEvent.bind(el);
      el.dispatchEvent=event=>{
        if(event.type==='beforeinput' && (refusal==='cancelled-input' || refusal==='partial-type' && typed++>0))return false;
        return original(event);
      };
      const input={doc:snap.doc,ref:node.ref,action:refusal==='partial-type'?'type':'fill',text:'abc',
        nativeSequence:1,nativeFence:{node},nativeDispatch:()=>receipts++};
      if(refusal==='stale')input.doc='foreign';
      if(refusal==='sensitive')el.type='password';
      if(refusal==='changed-after-focus')el.focus=()=>{el.labels=[{textContent:'Replacement'}];};
      if(refusal==='covered')page.document.elementFromPoint=()=>page.buy;
      if(refusal==='hidden')el.getBoundingClientRect=()=>({x:0,y:0,top:0,left:0,width:0,height:0,right:0,bottom:0});
      const result=await page.agent.act(input);
      assert.notEqual(result.code,'OK',refusal);
      assert.equal(receipts,0,refusal);
      if(refusal==='partial-type')assert.equal(el.value,'a','partial input is real but not a completed receipt');
    }
  }
  console.log('Input receipts: all checks passed (native-only, guarded, complete input; no partial typing).');
  process.exit(0);
}

if (process.argv[2] === 'validation-compat') {
  for (const userInvalid of [false, null, true]) {
    for (const native of [false, true]) {
      const page = fixture({size:3, native, readOnly:!native, userInvalid});
      page.inputs[2].attrs['aria-invalid'] = 'true';
      page.inputs[2].validationMessage = 'Required field';
      page.inputs[1].userInvalid = true;
      const snap = page.agent.snapshot();
      const invalid = snap.nodes.find(node => node.name === 'Field 2');
      assert.equal(invalid.invalid, 'true');
      assert.equal(invalid.validationMessage, 'Required field');
      assert.equal(snap.nodes.find(node => node.name === 'Street address').invalid,
        userInvalid === true ? 'true' : undefined);
      assert.equal(page.agent.query({name:'Field 2'}).code, 'OK');
      assert.equal(page.agent.extract({}).code, 'OK');
      if (!native) {
        const button = snap.nodes.find(node => node.role === 'button');
        assert.equal((await page.agent.act({doc:snap.doc,ref:button.ref,action:'click'})).code,'NEEDS_USER');
      }
    }
  }
  console.log('Validation compatibility: all checks passed');
  process.exit(0);
}

if (process.argv[2] === 'payload-binding') {
  for (const native of [true, false]) {
    for (const variant of process.argv[3] ? [process.argv[3]] : ['fields','value','name','file','exact']) {
      const page = fixture({size:variant === 'fields' ? 81 : variant === 'exact' ? 79 : 3,native});
      page.buy.type = 'submit'; page.buy.name = 'submitter'; page.buy.value = 'approved';
      if (variant === 'value' || variant === 'exact') page.inputs[2].value = 'x'.repeat(32768);
      if (variant === 'name') page.inputs[2].name = 'n'.repeat(81);
      if (variant === 'file') page.inputs[2].value = {name:'private-file'};
      const snap = page.agent.snapshot();
      const node = snap.nodes.find(node => node.role === 'button');
      const input = {doc:snap.doc,ref:node.ref,action:'click'};
      const before = page.agent.classifyEffect(input);
      assert.equal(before.code, ['fields','name','file'].includes(variant) ? 'INVALID' : undefined, variant);
      if (variant === 'fields') page.inputs[80].value = 'changed';
      if (variant === 'value') page.inputs[2].value += 'changed';
      const after = page.agent.classifyEffect(input);
      assert.equal(after.code, variant === 'exact' ? undefined : 'INVALID', variant);
      if (variant === 'exact') {
        assert.equal(after.payload_fields.length,80);
        assert.ok(after.payload_fields.some(([name,value])=>name==='Field 2' && value.length===32768));
      } else {
        const reply = await page.agent.act({...input,nativeSequence:1,
          nativeFence:{node,effect:before},approvedSubmit:{digest:'existing-native-owner'}});
        assert.equal(reply.code,'STALE_REF',variant);
        assert.equal(page.clicks,0);
        assert.equal((await page.agent.prepareInput(input)).code,'INVALID',variant);
      }
    }
    const changing=fixture({size:3,native});changing.buy.type='submit';
    changing.inputs[2].value='x'.repeat(32768);
    const initial=changing.agent.snapshot(),button=initial.nodes.find(node=>node.role==='button');
    const prepared=await changing.agent.prepareInput({doc:initial.doc,ref:button.ref,action:'click'});
    assert.equal(prepared.code,'OK');
    changing.inputs[2].value+='suffix';
    assert.equal(changing.agent.recheckInput({doc:initial.doc,ticket:prepared.ticket}).code,'STALE_REF');
    const page=fixture({size:3,native});page.buy.type='submit';
    page.inputs[2].name='  raw\nname  ';
    const snap=page.agent.snapshot(),node=snap.nodes.find(node=>node.role==='button');
    const effect=page.agent.classifyEffect({ref:node.ref,action:'click'});
    assert.ok(effect.payload_fields.some(([name])=>name==='  raw\nname  '),'payload names remain lossless');
    assert.equal(effect.form_fields_preview.find(field=>field.name==='raw name').value,'');
  }
  console.log('Payload binding: all checks passed');
  process.exit(0);
}

if (process.argv[2] === 'form') {
  const page = fixture({httpbin:true, size:3});
  // A formdata handler can stall the renderer, including the old ready
  // announcement that called snapshot. The VM bound makes this repro safe.
  page.form.onFormData = () => { for (;;) {} };
  const snap = page.snapshotWithinDeadline();
  assert.ok(snap.nodes.some(node => node.role === 'button'));
  assert.ok(snap.nodes.some(node => node.name === 'comments'));
  assert.deepEqual(page.formEvents, []);
  assert.equal(page.formReads, 0);
  assert.equal(page.submits, 0);
  assert.equal(page.clicks, 0);
  console.log('Form snapshot: all checks passed (no form events or submit).');
  process.exit(0);
}

if(process.argv[2]==='actions') {
  const {chromium}=await import('../../../../../linux/browser/node_modules/playwright-core/index.mjs');
  const browser=await chromium.launch({executablePath:process.env.UNBOUND_TEST_CHROMIUM || '/snap/bin/chromium',headless:true});
  try {
    const page=await browser.newPage({viewport:{width:900,height:700}});
    await page.route('**/*',route=>route.abort());
    await page.setContent(`<style>button,input{min-height:44px}#list{height:100px;overflow:auto}#partial{position:relative;width:200px;height:60px}#cover{position:absolute;left:70px;top:0;width:60px;height:60px;background:red}</style>
      <input aria-label="Cancelled" value="keep" id="cancel"><input aria-label="Edit" id="edit"><input aria-label="Next" id="next">
      <input type="date" aria-label="Date" value="2026-10-07" min="2026-10-01" max="2026-10-31">
      <input type="range" aria-label="Range" min="0" max="10" step="2" value="4">
      <input type="color" aria-label="Color" value="#112233">
      <input type="email" aria-label="Contact email" value="old@example.test">
      <input type="number" aria-label="Quantity" value="12">
      <input type="password" aria-label="Password" value="test-private-value">
      <select aria-label="Pick"><option value="a">Alpha</option><option value="b">Beta</option><optgroup disabled><option value="c">Closed</option></optgroup></select>
      <span style="position:relative;display:inline-block"><button id="partial">Partly covered</button><span id="cover"></span></span><canvas id="canvas" width="200" height="80"></canvas>
      <div contenteditable aria-label="Note">old note</div>
      <div id="list" aria-label="Items"><p style="height:600px">Start</p><p>Find last item</p></div>`);
    await page.evaluate(()=>{
      window.order=[];window.clicked=0;window.cancelled=0;
      document.querySelector('#cancel').addEventListener('beforeinput',e=>{window.cancelled++;e.preventDefault();});
      const button=document.querySelector('#partial');
      for(const type of ['pointerover','pointerenter','mouseover','pointerdown','mousedown','pointerup','mouseup','click'])button.addEventListener(type,e=>{window.order.push(type);if(type==='pointerdown'){window.pointerX=e.clientX;e.preventDefault();}if(type==='click'){window.clicked++;window.clickX=e.clientX;window.clickY=e.clientY;}});
    });
    await page.evaluate(source);
    let snap=await page.evaluate(()=>window.agent.snapshot());
    const node=name=>snap.nodes.find(n=>n.name===name && n.actionable);
    const act=(name,args)=>page.evaluate(input=>window.agent.act(input),{doc:snap.doc,ref:node(name).ref,...args});
    assert.equal((await act('Cancelled',{action:'fill',text:'discard'})).code,'INVALID');
    assert.equal(await page.locator('#cancel').inputValue(),'keep');assert.equal(await page.evaluate(()=>window.cancelled),1);
    assert.equal((await act('Cancelled',{action:'type',text:'discard'})).code,'INVALID');
    assert.equal(await page.locator('#cancel').inputValue(),'keep');
    assert.equal((await act('Edit',{action:'type',text:'abc'})).code,'OK');
    assert.equal(await page.locator('#edit').inputValue(),'abc');
    assert.equal((await act('Edit',{action:'fill',text:'abcd'})).input,'js');
    await act('Edit',{action:'press',key:'ArrowLeft'});await act('Edit',{action:'press',key:'Backspace'});
    assert.equal(await page.locator('#edit').inputValue(),'abd');
    await act('Edit',{action:'press',key:'Tab'});assert.equal(await page.evaluate(()=>document.activeElement.id),'next');
    assert.equal((await act('Note',{action:'fill',text:'new note'})).code,'OK');
    assert.equal(await page.locator('[contenteditable]').textContent(),'new note');
    for(const [name,type,replacement,append,appended,filled] of [
      ['Contact email','email','new@example.test','.more','new@example.test.more','filled@example.test'],
      // Numeric controls take a complete value, including for type-without-clear.
      ['Quantity','number','23','45','45','67'],
    ]) {
      for(const [args,expected] of [
        [{action:'type',text:replacement,clear:true},replacement],
        [{action:'type',text:append},appended],
        [{action:'fill',text:filled},filled],
        [{action:'type',text:'',clear:true},''],
        [{action:'fill',text:''},''],
      ]) {
        const reply=await act(name,args);
        assert.equal(reply.code,'OK',`${type} ${JSON.stringify(args)}: ${JSON.stringify(reply)}`);
        assert.equal(reply.input,'js');
        assert.equal(await page.locator(`input[type=${type}]`).inputValue(),expected);
      }
    }
    for(const text of ['2026-10','2026-02-30','2026-11-01']) {
      assert.equal((await act('Date',{action:'fill',text})).code,'INVALID');
      assert.equal(await page.locator('input[type=date]').inputValue(),'2026-10-07');
    }
    assert.equal((await act('Date',{action:'type',text:'2026-10-08'})).code,'OK');
    assert.equal((await act('Range',{action:'fill',text:'5'})).code,'INVALID');
    assert.equal(await page.locator('input[type=range]').inputValue(),'4');
    assert.equal((await act('Range',{action:'fill',text:'6'})).code,'OK');
    assert.equal((await act('Color',{action:'fill',text:'#abc'})).code,'INVALID');
    assert.equal(await page.locator('input[type=color]').inputValue(),'#112233');
    assert.equal((await act('Color',{action:'fill',text:'#aabbcc'})).code,'OK');
    assert.equal(await page.locator('input[type=range]').inputValue(),'6');
    assert.equal(await page.locator('input[type=color]').inputValue(),'#aabbcc');
    for(const values of [['b','missing'],['c'],['b','b']]) {
      assert.equal((await act('Pick',{action:'select',values})).code,'INVALID');
      assert.equal(await page.locator('select').inputValue(),'a');
    }
    await page.locator('#partial').scrollIntoViewIfNeeded();
    const clearBox=await page.locator('#partial').boundingBox();
    const coverBox=await page.locator('#cover').boundingBox();
    const centre={x:clearBox.x+clearBox.width*.5,y:clearBox.y+clearBox.height*.5};
    assert.equal(await page.evaluate(point=>document.elementFromPoint(point.x,point.y).id,centre),'cover','the centre is independently covered');
    const clearPoint={x:clearBox.x+clearBox.width*.2,y:clearBox.y+clearBox.height*.2};
    assert.ok(clearPoint.x<coverBox.x,'the independent point avoids the centre cover');
    assert.equal((await act('Partly covered',{action:'click'})).code,'OK');
    assert.equal(await page.evaluate(()=>window.clicked),1);
    // MouseEvent coordinates are integer CSS pixels; geometry may be fractional.
    assert.equal(await page.evaluate(()=>window.clickX),Math.trunc(clearPoint.x),'click uses the independently measured clear x');
    assert.equal(await page.evaluate(()=>window.clickY),Math.trunc(clearPoint.y),'click uses the independently measured clear y');
    assert.deepEqual(await page.evaluate(()=>window.order),['pointerover','pointerenter','mouseover','pointerdown','pointerup','click']);
    assert.equal((await act('Password',{action:'press',key:'Backspace'})).code,'NEEDS_USER');
    const scroll=await page.evaluate(doc=>window.agent.act({doc,action:'scroll',mode:'text',text:'Find last item'}),snap.doc);
    assert.equal(scroll.code,'OK');assert.equal(scroll.movement.moved,true);
    snap=await page.evaluate(()=>window.agent.snapshot());
    const button=await page.locator('#partial').boundingBox();
    const indexed=await page.evaluate(args=>window.agent.coordinateRef(args),{doc:snap.doc,x:button.x+10,y:button.y+10});
    assert.equal(indexed.code,'OK');assert.equal(indexed.ref,node('Partly covered').ref);
    const canvas=await page.locator('#canvas').boundingBox();
    const point=await page.evaluate(args=>window.agent.coordinateRef(args),{doc:snap.doc,x:canvas.x+10,y:canvas.y+10});
    assert.equal(point.code,'NEEDS_USER');
    await page.setContent('<button id="late" aria-label="Late target">Button</button>');
    await page.evaluate(()=>document.querySelector('#late').addEventListener('pointerdown',e=>e.target.setAttribute('aria-label','Changed target')));
    const late=await page.evaluate(()=>window.agent.snapshot());
    assert.equal((await page.evaluate(input=>window.agent.act(input),{doc:late.doc,ref:late.nodes.find(n=>n.name==='Late target').ref,action:'click'})).code,'TIMEOUT','a changed target after input is unknown, never a retryable stale ref');
    await page.setContent('<iframe srcdoc="<button>Framed action</button>"></iframe>');
    await page.frameLocator('iframe').locator('button').waitFor();
    const framed=await page.evaluate(()=>window.agent.snapshot());
    const child=framed.nodes.find(n=>n.name==='Framed action' && n.role==='button');
    assert.ok(child);
    assert.equal((await page.evaluate(input=>window.agent.act(input),{doc:framed.doc,ref:child.ref,action:'click'})).code,'FRAME_UNAVAILABLE');
    console.log('JS actions: all checks passed (cancel, caret, Tab, exact values, choices, clear point, scroll, secrets, canvas).');
  } finally {await browser.close();}
  process.exit(0);
}

if(process.argv[2]==='continuations') {
  const full=fixture({native:false,size:3}).agent.snapshot();
  const large=fixture({native:false,size:4000});
  let snap=large.agent.snapshot({max_chars:50000}),cached=null,chunk=null;
  for(let n=0;n<100 && snap.continuation;n++) {
    snap=large.agent.snapshot({max_chars:50000,continuation:snap.continuation});
    if(snap.isContinuation)cached=snap;
    if(snap.scanChunk){chunk=snap;break;}
  }
  assert.ok(cached);assert.ok(chunk);
  await new Promise(resolve=>process.stdout.write(JSON.stringify([full,cached,chunk]),resolve));process.exit(0);
}

if (process.argv[2] === 'geometry') {
  const layout = fixture({ size: 3 });
  assert.equal(layout.inputs[1].querySelector('input'), null);
  assert.equal(layout.form.querySelector('input,button'), layout.inputs[0]);
  assert.equal(layout.form.contains(layout.inputs[1]), true);
  const point = layout.inputs[1].getBoundingClientRect();
  assert.equal(layout.inputs[1].ownerDocument.elementFromPoint(50, point.top + 25), layout.inputs[1]);
  layout.buy.getBoundingClientRect();
  layout.form.getBoundingClientRect();
  assert.equal(layout.inputs[1].ownerDocument.elementFromPoint(50, point.top + 25), layout.inputs[1]);
  // The same shipped walk runs in Linux and the Android isolated world.
  // Advancing the clock simulates arbitrary CPU/load without taxing the host.
  for (const native of [false, true]) for (const clockStep of [0.01, 4, 16, 500]) {
    const slow = fixture({ native, size: 599, clockStep });
    const signatures = [];
    for (let attempt=0;attempt<3;attempt++) {
      const independent = slow.snapshotWithinDeadline();
      assert.equal(independent.scanLimited, false, 'elapsed time must not cut a completed work-bounded scan');
      assert.equal(independent.incomplete, false);
      assert.equal(independent.nodes.filter(node=>node.actionable).length, 600, 'all 600 actions are observed regardless of clock speed');
      signatures.push(independent.contentSignal);
    }
    assert.equal(new Set(signatures).size, 1);
    assert.ok(signatures[0]);
  }
  for (const native of [false,true]) for (const readyState of ['loading','interactive']) {
    const pending = fixture({native,size:3,readyState}).snapshotWithinDeadline();
    assert.equal(pending.nodes.filter(node=>node.actionable).length,4, 'pending resources do not block readable facts');
    assert.equal(pending.incomplete,true);
    assert.equal(pending.scanLimited,false);
  }
  const huge = fixture({ size: 4000 });
  const limited = huge.agent.snapshot();
  assert.equal(limited.scanLimited, true, 'the production node/work safety limits are still enforced');
  assert.equal(limited.incomplete, true);
  assert.ok(limited.continuation);
  assert.ok(limited.nodes.length <= 3000);
  assert.ok(limited.work <= 30000);
  assert.equal(limited.contentSignal, null);
  const extracted = huge.agent.extract();
  assert.equal(extracted.incomplete,true);
  assert.equal(extracted.scanLimited,true);
  assert.ok(extracted.continuation);
  const quiet = fixture({ size: 3 });
  const started = quiet.clock;
  assert.equal(await quiet.agent.waitStable(), true);
  assert.ok(quiet.clock-started>=400, 'a fresh quiet window is mandatory');
  assert.ok(quiet.clock-started<410, 'the last poll waits only for the remaining quiet window');
  console.log('Android fixture geometry: all checks passed (independent hit testing; production node/work safety limits).');
  process.exit(0);
}

const large = fixture();
const snapshot = large.agent.snapshot({ max_chars: 50000 });
assert.equal(snapshot.scanLimited, false);
assert.equal(snapshot.nodes.filter(node => node.actionable).length, 1001);
assert.equal(large.formReads, 0, 'snapshot must never construct FormData or fire formdata');
assert.ok(snapshot.nodes.length < 3000);
const address = snapshot.nodes.find(node => node.name === 'Street address');
const card = snapshot.nodes.find(node => node.sensitive === 'payment');
let sequence = 0;
function request(node, extra = {}) {
  return { doc: snapshot.doc, ref: node.ref, nativeSequence: ++sequence,
    nativeFence: { node }, ...extra };
}
assert.equal(address.sensitive,'personal');
assert.equal((await large.agent.act(request(address, { action: 'fill', text: '123 Main Street' }))).code, 'OK');
assert.equal(large.inputs[1].value, '123 Main Street');
assert.equal(large.agent.snapshot().nodes.find(n=>n.ref===address.ref).value,'<redacted>');
const ordinary=snapshot.nodes.find(node=>node.name==='Field 2');
assert.equal((await large.agent.act(request(ordinary,{action:'fill',text:'ordinary value'}))).code,'OK');
assert.equal(large.inputs[2].value,'ordinary value');
assert.equal((await large.agent.act(request(card, { action: 'fill', text: 'secret' }))).code, 'NEEDS_USER');
assert.equal(large.inputs[0].value, '');

const refreshed = large.agent.snapshot({ max_chars: 50000 });
const buy = refreshed.nodes.find(node => node.name === 'Buy now');
assert.equal((await large.agent.act(request(buy, { action: 'click' }))).code, 'OK');
assert.equal(large.clicks, 1, 'non-POST payment click follows the confirmed desktop path');
large.agent.nativeCancel(sequence + 1);
assert.equal((await large.agent.act(request(buy, { action: 'click' }))).code, 'STALE_REF');
assert.equal(large.clicks, 1, 'a timed-out action cannot dispatch later');
const changed = { ...buy, name: 'Other target' };
assert.equal((await large.agent.act(request(changed, { action: 'click' }))).code, 'STALE_REF');

// Native FormData retains the named submitter, and the approval effect fence
// rejects a changed payload even when a card field's preview stays redacted.
const posted = fixture({ size: 3 });
posted.buy.type = 'submit'; posted.buy.name = 'submitter'; posted.buy.value = 'approved';
const postSnapshot = posted.agent.snapshot();
const postNode = postSnapshot.nodes.find(node => node.role === 'button');
const effect = posted.agent.classifyEffect({ ref: postNode.ref, action: 'click' });
assert.ok(effect.payload_fields.some(([name, value]) => name === 'submitter' && value === 'approved'));
const postRequest = { doc: postSnapshot.doc, ref: postNode.ref, action: 'click',
  nativeSequence: 1, nativeFence: { node: postNode, effect }, approvedSubmit: { digest: 'native-contract-checks-digest' } };
posted.inputs[0].value = 'changed-after-approval';
assert.equal((await posted.agent.act(postRequest)).code, 'STALE_REF');
assert.equal(posted.clicks, 0);
posted.inputs[0].value = '';
assert.equal((await posted.agent.act(postRequest)).code, 'OK');
assert.equal(posted.clicks, 1);

// A normal blur formatter changes the preview value, not the button's identity.
// No effect fence is borrowed here; confirmed payload changes stay fenced above.
for (const action of ['click', 'press']) {
  const formatted = fixture({ size: 3 });
  formatted.form.attrs.method = 'get';
  formatted.buy.type = 'submit';
  formatted.buy.textContent = 'Continue';
  formatted.inputs[1].value = '12345';
  formatted.inputs[1].blur = () => { formatted.inputs[1].value = '123 45'; };
  const before = formatted.agent.snapshot();
  const node = before.nodes.find(node => node.role === 'button');
  const input = { doc: before.doc, ref: node.ref, action, key: 'Enter',
    nativeSequence: 1, nativeFence: { node } };
  assert.equal((await formatted.agent.act(input)).code, 'OK', `${action}: blur formatting must not stale the ref`);
  assert.equal(formatted.inputs[1].value, '123 45');
  assert.equal(action === 'click' ? formatted.clicks : formatted.submits, 1);
  formatted.buy.textContent = 'Changed target';
  formatted.buy.labels = [{ textContent: 'Changed target' }];
  assert.equal((await formatted.agent.act({ ...input, nativeSequence: 2 })).code, 'STALE_REF');
  assert.equal(action === 'click' ? formatted.clicks : formatted.submits, 1);
}

// Simulate a provider without document-start injection: initialize after load.
// Reads remain useful and the page-world bridge itself refuses actions.
const fallback = fixture({ native: false, readOnly: true, size: 3 });
const readable = fallback.agent.snapshot();
assert.equal(readable.title, 'Large checkout form');
const forbidden = readable.nodes.find(node => node.name === 'Buy now');
assert.equal((await fallback.agent.act({ doc: readable.doc, ref: forbidden.ref, action: 'click' })).code, 'NEEDS_USER');
assert.equal(fallback.clicks, 0);
console.log('Android page-agent fixture: all checks passed (1000 fields; one form analysis).');
