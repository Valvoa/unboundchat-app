import assert from 'node:assert/strict';
import { test } from 'node:test';
import { createHash } from 'node:crypto';
import { mkdtemp, readFile, readdir, rm } from 'node:fs/promises';
import { join } from 'node:path';
import { uploadFile } from '../upload_transport.mjs';

const bytes = Buffer.from('approved bytes');
const file = { id: 'file-1', name: 'proof.txt', mime: 'text/plain', size: bytes.length,
  digest: createHash('sha256').update(bytes).digest('hex'), bytes: bytes.toString('base64') };

test('only approved exact bytes reach the in-memory sink with no disk write', async t => {
  const directory = await mkdtemp(join(process.cwd(), 'upload-test-'));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const expected = { doc: 'doc', signature: 'field', origin: 'https://example.org' };
  let calls = 0;
  const result = await uploadFile({ file, expected, directory, isCurrent: () => true,
    inspect: async () => expected,
    assign: async buffer => {
      calls++;
      assert.ok(Buffer.isBuffer(buffer));
      assert.deepEqual(buffer, bytes);
      assert.deepEqual(await readdir(directory), []);
    }, readback: async () => [{ name: file.name, size: bytes.length }] });
  assert.equal(result.code, 'OK');
  assert.equal(calls, 1);
  assert.deepEqual(await readdir(directory), []);
});

test('logical Unicode filename does not become a filesystem staging name', async t => {
  const directory=await mkdtemp(join(process.cwd(),'upload-test-'));
  t.after(()=>rm(directory,{recursive:true,force:true}));
  const approved={...file,name:'📎'.repeat(70)+'.txt'};
  assert.ok(Buffer.byteLength(approved.name)>255);
  let sends=0;
  const result=await uploadFile({file:approved,expected:{},directory,
    isCurrent:()=>true,inspect:async()=>({}),
    assign:async buffer=>{sends++;assert.deepEqual(buffer,bytes);assert.deepEqual(await readdir(directory),[]);},
    readback:async()=>[{name:approved.name,size:approved.size}]});
  assert.equal(result.code,'OK');
  assert.equal(sends,1);
  assert.deepEqual(await readdir(directory),[]);
});

for (const changed of ['bytes','field','origin','tab','document']) {
  test(`changed ${changed} refuses before assignment`, async t => {
    const directory = await mkdtemp(join(process.cwd(), 'upload-test-'));
    t.after(() => rm(directory, {recursive:true,force:true}));
    const expected = {doc:'original',signature:'field',origin:'https://example.org',tab:'one'};
    const next = {...expected};
    if(changed==='field')next.signature='other';
    if(changed==='origin')next.origin='https://other.example.org';
    if(changed==='tab')next.tab='two';
    if(changed==='document')next.doc='new';
    let sends=0;
    const result=await uploadFile({file:changed==='bytes'?{...file,bytes:Buffer.from('wrong bytes!!!').toString('base64')}:file,
      expected,directory,isCurrent:()=>true,inspect:async()=>next,
      assign:async()=>{sends++;},readback:async()=>[]});
    assert.equal(result.code,'UPLOAD_CHANGED');assert.equal(sends,0);
    assert.deepEqual(await readdir(directory),[]);
  });
}
test('lost assignment reply stays UNKNOWN and is sent only once', async t => {
  const directory=await mkdtemp(join(process.cwd(),'upload-test-'));
  t.after(()=>rm(directory,{recursive:true,force:true}));
  let sends=0;
  const result=await uploadFile({file,expected:{},directory,isCurrent:()=>true,
    inspect:async()=>({}),assign:async()=>{sends++;throw new Error('reply lost');},readback:async()=>[]});
  assert.equal(result.code,'TIMEOUT');assert.equal(sends,1);
});
test('Stop after assignment rejects a late success', async t => {
  const directory=await mkdtemp(join(process.cwd(),'upload-test-'));
  t.after(()=>rm(directory,{recursive:true,force:true}));
  let current=true;
  const result=await uploadFile({file,expected:{},directory,isCurrent:()=>current,
    inspect:async()=>({}),assign:async()=>{current=false;},readback:async()=>[{name:file.name,size:file.size}]});
  assert.equal(result.code,'TIMEOUT');
});
test('wrong readback is UNKNOWN and never retried', async t => {
  const directory=await mkdtemp(join(process.cwd(),'upload-test-'));
  t.after(()=>rm(directory,{recursive:true,force:true}));
  const result=await uploadFile({file,expected:{},directory,isCurrent:()=>true,
    inspect:async()=>({}),assign:async()=>{},readback:async()=>[{name:'other',size:file.size}]});
  assert.equal(result.code,'TIMEOUT');
});
test('last native identity fence refuses before dispatch', async t => {
  const directory=await mkdtemp(join(process.cwd(),'upload-test-'));
  t.after(()=>rm(directory,{recursive:true,force:true}));
  const result=await uploadFile({file,expected:{},directory,isCurrent:()=>true,
    inspect:async()=>({}),deferredDispatch:true,
    assign:async()=>{throw new Error('native target replaced');},readback:async()=>[]});
  assert.equal(result.code,'UPLOAD_CHANGED');
  assert.deepEqual(await readdir(directory),[]);
});
test('Linux and WebView2 use the same isolated metadata fence', async () => {
  const {uploadFactsFunction}=await import('../upload_transport.mjs');
  const dart=await readFile(new URL('../../../lib/services/agent/browser/browser_upload_transport.dart',import.meta.url),'utf8');
  assert.equal(dart.split("const browserUploadFactsFunction = r'''")[1].split("''';")[0],uploadFactsFunction);
});
