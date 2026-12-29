import assert from 'node:assert/strict';
import { test } from 'node:test';

test('CDP reader emits only observed, redacted facts and clear feature status', async () => {
  const { readDomObservations } = await import('../dom_observations.mjs');
  let current = true;
  const methods = [];
  const result = await readDomObservations({ doc:'a'.repeat(32), refs:new Map([[7,'e1'],[9,'e2']]),
    scanListeners:true,isCurrent:() => current, sanitizeObservationText:async texts => texts.map(text=>text.replaceAll('secret','<redacted>')),
    transport:async (method, params) => {
      methods.push(method);
      if (method === 'Accessibility.getFullAXTree') return {nodes:[
        {backendDOMNodeId:7,role:{value:'button'},name:{value:'secret'},value:{value:'never-export'},
          properties:[{name:'expanded',value:{value:false}}]},
        {backendDOMNodeId:8,name:{value:'unobserved'}}]};
      if (method === 'DOM.resolveNode') return {object:{objectId:'owned'}};
      if (method === 'DOMDebugger.getEventListeners') return {listeners:[{type:'click',handler:{description:'secret code'}}]};
      if (method === 'Runtime.releaseObject') return {};
      if (method === 'DOMSnapshot.captureSnapshot') return {strings:['private'],documents:[{
        nodes:{backendNodeId:[7],contentDocumentIndex:{index:[0],value:[1]}},layout:{nodeIndex:[0],bounds:[[1,2,30,40]],paintOrders:[5]}},
        {nodes:{backendNodeId:[9]},scrollOffsetX:3,scrollOffsetY:25,layout:{nodeIndex:[0],bounds:[[1,2,3,4]]}}]};
      throw new Error('private transport detail');
    }});
  assert.equal(result.facts.e1.name,'<redacted>');
  assert.equal(result.facts.e1.value,undefined);
  assert.equal(result.facts.e1.clickListener,true);
  assert.deepEqual(result.facts.e1.bounds,[1,2,30,40]);
  assert.equal(result.features.closedShadow,'unsupported');
  assert.equal(result.facts.e2.frameOwnerRef,'e1');
  assert.deepEqual(result.facts.e2.documentScroll,{x:3,y:25});
  assert.doesNotMatch(JSON.stringify(result),/private|never-export|secret code|unobserved/);
  assert.ok(methods.includes('Runtime.releaseObject'));
  current = false;
  const stale = await readDomObservations({doc:'a'.repeat(32),refs:new Map([[7,'e1']]),
    isCurrent:() => current,sanitizeObservationText:async texts => texts,transport:async () => assert.fail('stale owner dispatched')});
  assert.deepEqual(stale.facts,{});
  assert.equal(stale.status,'stale');
});

test('installed Chromium supplies AX, closed-shadow and listener hints', async () => {
  const {chromium} = await import('../node_modules/playwright-core/index.mjs');
  const {readDomObservations} = await import('../dom_observations.mjs');
  const {withDeadline,loadPageAgent} = await import('./support.mjs');
  const browser = await chromium.launch({headless:true,
    executablePath:process.env.UNBOUND_TEST_CHROMIUM || '/snap/bin/chromium'});
  try {
    const page = await browser.newPage();
    await page.route('**/*',route=>route.abort());
    await page.setContent('<button id="real" aria-label="Real browser name" aria-expanded="false">Different text</button><div><div><div><div><div><div><closed-widget id="host"></closed-widget></div></div></div></div></div></div><input id="password" aria-label="synthetic-secret" type="password" value="synthetic-secret">');
    await page.evaluate(() => {
      document.querySelector('#real').addEventListener('click',()=>{});
      document.querySelector('#host').attachShadow({mode:'closed'}).innerHTML='<button>Closed child</button>';
    });
    const session=await page.context().newCDPSession(page);
    const {root}=await session.send('DOM.getDocument',{depth:-1,pierce:true});
    const refs=new Map();
    const visit=node=> {
      const attrs=node.attributes || [], index=attrs.indexOf('id');
      if(index>=0&&attrs[index+1]==='real')refs.set(node.backendNodeId,'e1');
      if(index>=0&&attrs[index+1]==='host')refs.set(node.backendNodeId,'e2');
      if(index>=0&&attrs[index+1]==='password')refs.set(node.backendNodeId,'e3');
      for(const child of node.children || [])visit(child);
    };
    visit(root);assert.equal(refs.size,3);
    const {frameTree}=await session.send('Page.getFrameTree');
    const {executionContextId}=await session.send('Page.createIsolatedWorld',{
      frameId:frameTree.frame.id,worldName:'observation_fixture'});
    await session.send('Runtime.evaluate',{expression:await loadPageAgent('privateReader'),contextId:executionContextId});
    const snap=(await session.send('Runtime.evaluate',{expression:'window.privateReader.snapshot()',contextId:executionContextId,returnByValue:true})).result.value;
    const ref=snap.nodes.find(node=>node.name==='Real browser name').ref;
    const target=(await session.send('Runtime.evaluate',{expression:`window.privateReader.observationTarget(${JSON.stringify({doc:snap.doc,ref})})`,contextId:executionContextId})).result;
    assert.ok(target.objectId,'observed ref resolves privately to a CDP node');
    const described=await session.send('DOM.describeNode',{objectId:target.objectId});
    assert.equal(described.node.backendNodeId,[...refs.keys()][0]);
    await session.send('Runtime.releaseObject',{objectId:target.objectId});
    const sanitized=(await session.send('Runtime.evaluate',{expression:
      'window.privateReader.sanitizeObservationText(["synthetic-secret"])',
      contextId:executionContextId,returnByValue:true})).result.value;
    assert.deepEqual(sanitized,{code:'OK',texts:['<redacted>']});
    const result=await readDomObservations({doc:'a'.repeat(32),refs,scanListeners:true,
      transport:(method,params)=>withDeadline(session.send(method,params),2000),
      isCurrent:()=>true,sanitizeObservationText:async texts=> {
        const response=(await session.send('Runtime.evaluate',{expression:
          `window.privateReader.sanitizeObservationText(${JSON.stringify(texts)})`,
          contextId:executionContextId,returnByValue:true})).result.value;
        assert.equal(response.code,'OK');return response.texts;
      }});
    assert.equal(result.facts.e1.name,'Real browser name');
    assert.equal(result.facts.e1.expanded,false);
    assert.equal(result.facts.e1.clickListener,true);
    assert.equal(result.facts.e2.closedShadow,true);
    assert.equal(result.features.paint,'available');
    assert.ok(result.facts.e1.bounds.length===4);
    assert.ok(result.facts.e3, 'password node is observed; the privacy check is not empty');
    assert.doesNotMatch(JSON.stringify(result),/synthetic-secret/);
  } finally {await browser.close();}
});


test('closed-shadow probes bound each candidate and never request a full tree', async () => {
  const {readDomObservations}=await import('../dom_observations.mjs');
  const probes=[];
  const result=await readDomObservations({doc:'a'.repeat(32),refs:new Map(Array.from({length:50},(_,i)=>[i+1,'e'+(i+1)])),isCurrent:()=>true,
    sensitiveRefs:new Set(['e2']),sanitizeObservationText:async texts=>texts,
    transport:async(method,params)=> {
      assert.notEqual(method,'DOM.getDocument');
      if(method==='DOM.describeNode') {
        assert.equal(params.depth,1);assert.equal(params.pierce,true);assert.notEqual(params.backendNodeId,2);
        probes.push(params.backendNodeId);
        return {node:{backendNodeId:params.backendNodeId,shadowRoots:[{shadowRootType:'closed'}]}};
      }
      return {};
    }});
  assert.ok(probes.length>0 && probes.length<=32);assert.equal(result.limited,true);assert.equal(result.facts.e1.closedShadow,true);
});
