import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { test } from 'node:test';
import { DriverClient } from './support.mjs';
import { startTaskFixtureServer } from './task_fixture_server.mjs';
const executable=process.env.UNBOUND_TEST_CHROMIUM;
for(let repeat=0;repeat<Number(process.env.UNBOUND_UNCERTAIN_REPEATS || 1);repeat++) {
test('uncertain submit returns unknown and releases the command queue',{timeout:45000},async t=>{
  const site=await startTaskFixtureServer(); t.after(site.close);
  const origins=new Set([site.origin,site.foreignOrigin]);
  const client=new DriverClient({authorize:m=>({allow:origins.has(new URL(m.url).origin)})});
  t.after(async()=>{if(client.child.exitCode===null)await client.close();});
  await client.start({executable,agentName:'__ubcAx_tasks'});
  await client.command('navigate',{url:site.url('uncertain-submit')});
  const snap=(await client.command('axSnapshot',{})).result;
  const ref=snap.nodes.find(n=>n.name==='Submit once' && n.role!=='generic').ref;
  const effect=(await client.command('axClassify',{ref,action:'click'})).result;
  const digest=createHash('sha256').update(JSON.stringify(effect.payload_fields)).digest('hex');
  const reply=await client.command('axAct',{doc:snap.doc,ref,action:'click',
    approvedSubmit:{url:effect.action_url,method:'post',enctype:'application/x-www-form-urlencoded',digest}},22000);
  assert.equal(reply.result?.code,'TIMEOUT',JSON.stringify(reply));
  assert.equal(site.count('/api/uncertain','POST'),1);
  const snapshot=await client.command('axSnapshot',{},9000);
  assert.ok(snapshot.result || snapshot.error?.reason==='timeout',
    'the queued read must return a snapshot or a typed timeout');
  const queued=await client.command('navigate',{url:site.url('form-controls')},5000);
  assert.ok(queued.result,'a queued navigation must run after an unknown submit and read');
  const recovered=await client.command('axSnapshot',{},9000);
  assert.ok(recovered.result,'page reads recover after navigating away');
  assert.equal(site.count('/api/uncertain','POST'),1);
});

}
