import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {test} from 'node:test';
import vm from 'node:vm';

const source=await readFile(new URL('../driver.mjs',import.meta.url),'utf8');
function definition(name) {
  const match=source.match(new RegExp(`^(?:async )?function ${name}\\([^]*?^}`, 'm'));
  assert.ok(match,name);return match[0];
}
for (const url of ['about:blank','about:srcdoc']) test(`local child receipt survives frame detachment during tree lookup: ${url}`,async()=>{
  const state={primaryFrameIds:new Set(['main','child']),pageSession:{send:async method=>{
    if(method==='Page.getFrameTree') {
      state.primaryFrameIds.delete('child');
      return {frameTree:{frame:{id:'main'},childFrames:[]}};
    }
    assert.fail('a detached empty child must not stop its owning page');
  }}};
  const events=[];
  const context=vm.createContext({tabState:()=>state,isCurrentNavigationOwner:()=>true,
    frameTreeIds:tree=>[tree.frame.id],recordNavigationBlock:()=>events.push('blocked'),
    enqueueOutput:async event=>events.push(event),emitDiagnostic:()=>{}});
  vm.runInContext(definition('isEmptyChildNavigation')+'\n'+definition('blockDisallowedDocumentNavigation'),context);
  await context.blockDisallowedDocumentNavigation({url,frameId:'child'},{frameId:'main'});
  assert.deepEqual(events,[]);
});

for (const [frameId,url] of [['main','about:blank'],['main','about:srcdoc'],['child','data:text/html,x'],['child','blob:https://example.com/id'],['child','file:///tmp/x'],['child','javascript:void(0)'],['unknown','about:blank']]) {
  test(`document refusal remains strict: ${frameId} ${url.split(':')[0]}`,async()=>{
    let blocks=0,stops=0;
    const context=vm.createContext({tabState:()=>({primaryFrameIds:new Set(['main','child']),pageSession:{send:async method=>{
      if(method==='Page.stopLoading'){stops++;return {};}
      return {frameTree:{frame:{id:'main'},childFrames:[]}};
    }}}),isCurrentNavigationOwner:()=>true,frameTreeIds:tree=>[tree.frame.id],
      recordNavigationBlock:()=>blocks++,enqueueOutput:async()=>{},emitDiagnostic:()=>{}});
    vm.runInContext(definition('isEmptyChildNavigation')+'\n'+definition('blockDisallowedDocumentNavigation'),context);
    await context.blockDisallowedDocumentNavigation({url,frameId},{frameId:'main'});
    assert.equal(blocks,1);assert.equal(stops,1);
  });
}
