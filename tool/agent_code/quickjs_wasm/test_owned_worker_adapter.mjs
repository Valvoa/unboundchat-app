// Actual compiled adapter component fixtures; no mocked Asyncify/C VM.
// Host protocol fixtures below are NOT evidence of a real Dart permission UI.
// Node's actual joined Worker.terminate is NOT a browser-thread death receipt.
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import path from 'node:path';
import {pathToFileURL, fileURLToPath} from 'node:url';
import {Worker, isMainThread, parentPort, workerData} from 'node:worker_threads';
import {test} from 'node:test';
import {OwnedWasmWorkerAdapter} from './owned_worker_adapter.mjs';
import {OwnedGuestJobCoordinator} from './owned_job_coordinator.mjs';

const owner = 882;
const nonce = 'b'.repeat(32);
if (!isMainThread) {
  const factory = (await import(pathToFileURL(path.join(workerData.directory, 'owned_runtime.mjs')).href)).default;
  let guestModules = null;
  if (workerData.parity) {
    const root = path.dirname(fileURLToPath(import.meta.url));
    const manifest = JSON.parse(await readFile(path.join(root, 'source_manifest.json'), 'utf8'));
    guestModules = await Promise.all(manifest.guestRegistry.map(async entry => ({name:entry.name,
      source:await readFile(path.resolve(root,entry.path),'utf8')})));
  }
  const adapter = new OwnedWasmWorkerAdapter({factory, guestModules,
    wasmBinary: await readFile(path.join(workerData.directory, 'owned_runtime.wasm')),
    owner, nonce, emit: message => parentPort.postMessage(message)});
  let address = 0;
  parentPort.on('message', message => {
    try {
      if (message.kind === 'run') {
        (message.request ? adapter.runRequest(message.request) : adapter.run(message.source)).catch(() => parentPort.postMessage({owner, nonce, kind: 'fixture_fault'}));
      } else if (message.kind === 'snapshot') {
        parentPort.postMessage({owner, nonce, kind: 'snapshot',
          count: address ? new DataView(adapter.module.HEAPU8.buffer).getUint32(address, true) : 0,
          state: adapter.coordinator.snapshot(), activeExport: adapter.activeExport});
      } else adapter.receive(message);
    } catch {
      parentPort.postMessage({owner, nonce, kind: 'fixture_fault'});
    }
  });
  // Capture a data-only counter before the guest starts. Snapshot never calls C.
  await adapter.initialize();
  address = await adapter.module.ccall('ubq_checkpoint_counter', 'number', [], [], {async: true});
  assert.ok(address > 0);
  parentPort.postMessage({owner, nonce, kind: 'fixture_counter_ready'});
} else {
  const directory = process.env.UNBOUND_QUICKJS_ARTIFACT_DIR;
  assert.ok(directory, 'explicit detached artifact directory required');
  async function fixture(t, {parity = false} = {}) {
    const worker = new Worker(new URL(import.meta.url), {workerData: {directory, parity}});
    const events = [], waits = new Set();
    let retired = false;
    worker.on('message', message => {
      assert.equal(message.owner, owner); assert.equal(message.nonce, nonce);
      assert.ok(events.length < 512, 'bounded original events');
      events.push(message);
      for (const wait of waits) if (wait.kind === message.kind || ['fixture_fault', 'fault'].includes(message.kind)) {
        waits.delete(wait);
        if (wait.kind === message.kind) {message.consumed = true; wait.resolve(message);}
        else wait.reject(new Error(message.kind));
      }
    });
    worker.on('error', error => {for (const wait of waits) wait.reject(error); waits.clear();});
    worker.on('exit', code => {retired = true; for (const wait of waits) wait.reject(new Error('actual_worker_exit_' + code)); waits.clear();});
    const next = kind => {
      const fault = events.find(message => ['fixture_fault', 'fault'].includes(message.kind));
      if (fault) return Promise.reject(new Error(fault.kind));
      const prior = events.find(message => message.kind === kind && !message.consumed);
      if (prior) {prior.consumed = true; return Promise.resolve(prior);}
      return new Promise((resolve, reject) => waits.add({kind, resolve, reject}));
    };
    const send = fields => worker.postMessage({owner, nonce, ...fields});
    t.after(async () => {
      if (!retired) {send({kind: 'cancel'}); await worker.terminate();}
      assert.equal(retired, true);
      assert.equal(waits.size, 0);
    });
    await next('ready'); await next('fixture_counter_ready');
    return {next, send, events};
  }
  const human = (f, id, sequence = 1) => f.send({kind: 'permission', id, sequence, waiting: true});
  const reply = (f, id, value) => f.send({kind: 'reply', id, value});

  test('idle original guest Promise parks its complete job queue and replies once', {timeout: 10000}, async t => {
    const f = await fixture(t);
    f.send({kind: 'run', source: "(async()=>{const x=await __ub_rpc('read_file',{});return x.answer;})()"});
    const rpc = await f.next('rpc'); await f.next('idle');
    human(f, rpc.id); f.send({kind: 'pause', sequence: 1});
    const parked = await f.next('parked');
    assert.equal(parked.receipt.kind, 'idle_guest_jobs');
    assert.deepEqual(parked.receipt.ownerIds, [rpc.id]);
    f.send({kind: 'snapshot'}); assert.equal((await f.next('snapshot')).activeExport, false);
    reply(f, rpc.id, {answer: 42});
    await f.next('unparked');
    assert.equal((await f.next('delivered')).id, rpc.id);
    const terminal = await f.next('terminal');
    assert.equal(terminal.reply, 42); assert.equal(terminal.cancelled, false);
    assert.equal(f.events.filter(event => event.kind === 'delivered').length, 1);
  });

  test('mixed human and working original RPC owners refuse pause until both wait', {timeout: 10000}, async t => {
    const f = await fixture(t);
    f.send({kind: 'run', source: "(async()=>{const a=__ub_rpc('a',{}),b=__ub_rpc('b',{});const x=await Promise.all([a,b]);return x;})()"});
    const a = await f.next('rpc'), b = await f.next('rpc'); await f.next('idle');
    human(f, a.id); f.send({kind: 'pause', sequence: 1});
    assert.equal((await f.next('park_refused')).sequence, 1);
    human(f, b.id); f.send({kind: 'pause', sequence: 2});
    assert.deepEqual((await f.next('parked')).receipt.ownerIds, [a.id, b.id]);
    reply(f, a.id, 7); reply(f, b.id, 8);
    assert.deepEqual((await f.next('terminal')).reply, [7, 8]);
  });

  test('a second RPC registered before host posting prevents unseen-owner refund', {timeout: 10000}, async t => {
    const f = await fixture(t);
    f.send({kind: 'run', source: "(async()=>{const a=__ub_rpc('a',{});const b=__ub_rpc('unseen',{});return await Promise.all([a,b]);})()"});
    const a = await f.next('rpc');
    // Only the first posted owner is reviewed. The worker already owns b.
    human(f, a.id); f.send({kind: 'pause', sequence: 1});
    assert.equal((await f.next('park_refused')).sequence, 1);
    const b = await f.next('rpc'); reply(f, a.id, 1); reply(f, b.id, 2);
    assert.deepEqual((await f.next('terminal')).reply, [1, 2]);
  });

  test('real tight-loop stack park holds checkpoints and resumes original continuation', {timeout: 10000}, async t => {
    const f = await fixture(t);
    f.send({kind: 'run', source: "(async()=>{const p=__ub_rpc('review',{});let n=0;while(n<20000000)n++;return {n,reply:await p};})()"});
    const rpc = await f.next('rpc'); human(f, rpc.id); f.send({kind: 'pause', sequence: 1});
    assert.equal((await f.next('parked')).receipt.kind, 'asyncify_stack');
    f.send({kind: 'snapshot'}); const before = await f.next('snapshot');
    await new Promise(resolve => setTimeout(resolve, 50));
    f.send({kind: 'snapshot'}); const during = await f.next('snapshot');
    assert.equal(during.count, before.count); assert.equal(during.state.isParked, true);
    f.send({kind: 'resume', sequence: 1}); await f.next('resumed');
    reply(f, rpc.id, 42);
    assert.deepEqual((await f.next('terminal')).reply, {n: 20000000, reply: 42});
    assert.equal(f.events.filter(event => event.kind === 'rpc').length, 1);
  });

  test('actual regexp continuation parks and cancellation joins cooperative guest destruction', {timeout: 10000}, async t => {
    const f = await fixture(t);
    f.send({kind: 'run', source: "__ub_rpc('review',{});/(a+)+$/.test('a'.repeat(36)+'!')"});
    const rpc = await f.next('rpc'); human(f, rpc.id); f.send({kind: 'pause', sequence: 1});
    assert.equal((await f.next('parked')).receipt.kind, 'asyncify_stack');
    f.send({kind: 'cancel'});
    const terminal = await f.next('terminal');
    assert.equal(terminal.cancelled, true); assert.equal(terminal.cooperativeDestroyed, true);
    assert.equal(f.events.filter(event => event.kind === 'delivered').length, 0);
  });

  test('working RPC with no prompt retains work clock and has no parked receipt', {timeout: 10000}, async t => {
    const f = await fixture(t);
    f.send({kind: 'run', source: "__ub_rpc('working',{});while(true){}"});
    await f.next('rpc'); f.send({kind: 'pause', sequence: 1});
    await f.next('park_refused');
    f.send({kind: 'snapshot'}); const before = await f.next('snapshot');
    await new Promise(resolve => setTimeout(resolve, 50));
    f.send({kind: 'snapshot'}); const after = await f.next('snapshot');
    assert.ok(after.count > before.count);
    assert.equal(after.state.isParked, false);
    f.send({kind: 'cancel'}); assert.equal((await f.next('terminal')).cancelled, true);
  });

  test('new pause revisions after human withdrawal cannot reuse prior authority', {timeout: 10000}, async t => {
    const f = await fixture(t);
    f.send({kind: 'run', source: "(async()=>await __ub_rpc('review',{}))()"});
    const rpc = await f.next('rpc'); await f.next('idle');
    human(f, rpc.id); f.send({kind: 'pause', sequence: 1}); await f.next('parked');
    f.send({kind: 'permission', id: rpc.id, sequence: 2, waiting: false});
    await f.next('unparked');
    f.send({kind: 'pause', sequence: 2}); await f.next('park_refused');
    human(f, rpc.id, 3); f.send({kind: 'pause', sequence: 3});
    assert.equal((await f.next('parked')).receipt.sequence, 3);
    f.send({kind: 'cancel'}); assert.equal((await f.next('terminal')).cancelled, true);
  });

  test('coordinator rejects stale owner, forged incomplete park and post-close admission', () => {
    const job = new OwnedGuestJobCoordinator({owner, nonce});
    job.admit(1); job.permission(1, 1, true); assert.equal(job.requestPark(1), true);
    assert.throws(() => job.commitPark('idle_guest_jobs', {activeExport: false,
      promisePending: true, pendingJobs: 1, deliveryQueueLength: 0, jobAdmissionClosed: true}));
    assert.throws(() => job.permission(1, 1, false));
    job.close(); assert.throws(() => job.admit(2));
  });

  test('guest evaluation rejection stays failure rather than manufactured cancellation', {timeout: 10000}, async t => {
    const f = await fixture(t);
    f.send({kind: 'run', source: "throw new Error('fixture')"});
    const terminal = await f.next('terminal');
    assert.equal(terminal.status, -1); assert.equal(terminal.cancelled, false);
    assert.equal(terminal.cooperativeDestroyed, true);
  });

  const request = code => ({code,rpc:true,inputs:[],pdf:false,xlsx:false,stdlib:false});
  test('actual guest timer prevents human refund and late original RPC remains joined', {timeout:10000}, async t => {
    const f = await fixture(t,{parity:true});
    f.send({kind:'run',request:request("const reviewed=tools.review({});const timer=new Promise(resolve=>{setTimeout(async()=>{resolve(await tools.timer({atTimer:true}));},1000);});await reviewed;await timer;return 42;")});
    const review = await f.next('rpc');
    human(f,review.id);f.send({kind:'pause',sequence:1});
    assert.equal((await f.next('park_refused')).sequence,1);
    assert.equal(f.events.some(event=>event.kind==='parked'),false);
    reply(f,review.id,true);await f.next('delivered');
    const timer = await f.next('rpc');
    assert.equal(timer.tool,'timer');assert.deepEqual(timer.arguments,{atTimer:true});
    assert.equal(f.events.some(event=>event.kind==='terminal'),false);
    reply(f,timer.id,true);
    const terminal=await f.next('terminal');
    assert.equal(terminal.cancelled,false);assert.equal(terminal.reply.result,42);
    assert.equal(f.events.filter(event=>event.kind==='rpc').length,2);
  });

  test('pending actual interval refuses refund and cancel retires cooperative timer owner', {timeout:10000}, async t => {
    const f = await fixture(t,{parity:true});
    f.send({kind:'run',request:request("setInterval(()=>{},1000);await tools.review({});return 7;")});
    const review=await f.next('rpc');human(f,review.id);f.send({kind:'pause',sequence:1});
    assert.equal((await f.next('park_refused')).sequence,1);
    f.send({kind:'cancel'});
    const terminal=await f.next('terminal');assert.equal(terminal.cancelled,true);assert.equal(terminal.cooperativeDestroyed,true);
    assert.equal(f.events.filter(event=>event.kind==='delivered').length,0);
  });

  test('cell return destroys an undispatched timer without forwarding its future RPC', {timeout:10000}, async t => {
    const f = await fixture(t,{parity:true});
    f.send({kind:'run',request:request("setTimeout(()=>{void tools.write_file({path:'/chat/a',content:'late'});},1000);return 9;")});
    const terminal=await f.next('terminal');assert.equal(terminal.cancelled,false);assert.equal(terminal.reply.result,9);
    assert.equal(f.events.filter(event=>event.kind==='rpc').length,0);
    assert.equal(terminal.cooperativeDestroyed,true);
  });

  test('actual timer withdrawal admits park but newly queued work revokes the old clock receipt', {timeout:10000}, async t => {
    const f = await fixture(t,{parity:true});
    f.send({kind:'run',request:request("const timer=setTimeout(()=>{},10000);await tools.change({});clearTimeout(timer);const answer=await tools.review({});setTimeout(()=>{},1000);await tools.work({});return answer;")});
    const change=await f.next('rpc');human(f,change.id);f.send({kind:'pause',sequence:1});
    assert.equal((await f.next('park_refused')).sequence,1);
    reply(f,change.id,true);await f.next('delivered');
    const review=await f.next('rpc');human(f,review.id);f.send({kind:'pause',sequence:2});
    const parked=await f.next('parked');assert.equal(parked.receipt.sequence,2);
    reply(f,review.id,42);await f.next('unparked');await f.next('delivered');
    const work=await f.next('rpc');human(f,work.id);f.send({kind:'pause',sequence:3});
    assert.equal((await f.next('park_refused')).sequence,3);
    reply(f,work.id,true);
    const terminal=await f.next('terminal');assert.equal(terminal.cancelled,false);assert.equal(terminal.reply.result,42);
    assert.equal(f.events.filter(event=>event.kind==='parked').length,1);
  });

}
