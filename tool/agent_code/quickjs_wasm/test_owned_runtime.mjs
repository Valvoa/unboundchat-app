// Actual compiled WASM contract tests; no mocked Asyncify or guest IDs.
// Node Worker termination is awaited here; this is NOT a browser-thread receipt.
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import path from 'node:path';
import {pathToFileURL} from 'node:url';
import {Worker, isMainThread, parentPort, workerData} from 'node:worker_threads';
import {test} from 'node:test';

const nonce = '3'.repeat(48);
const owner = 731;
if (!isMainThread) {
  let module, controls, active = false, cancelled = false, eligible = true;
  let counterAddress = 0;
  const queuedResults = [];
  const admitted = new Set();
  const send = message => parentPort.postMessage({owner, nonce, ...message});
  const count = () => counterAddress ? new DataView(module.HEAPU8.buffer).getUint32(counterAddress, true) : 0;
  const invoke = async (name, types = [], args = []) => {
    assert.equal(active, false, 'compiled_reentry');
    active = true;
    try {return await module.ccall(name, 'number', types, args, {async: true});}
    finally {active = false;}
  };
  async function withString(text, action) {
    const data = new TextEncoder().encode(text);
    const pointer = module._malloc(data.length + 1);
    assert.ok(pointer > 0);
    module.HEAPU8.set(data, pointer);
    module.HEAPU8[pointer + data.length] = 0;
    try {return await action(pointer, data.length);} finally {module._free(pointer);}
  }
  async function deliverQueued() {
    assert.equal(active, false);
    while (queuedResults.length) {
      const reply = queuedResults.shift();
      assert.ok(admitted.has(reply.id));
      const result = await withString(JSON.stringify(reply.value), (pointer, length) =>
        invoke('ubq_deliver_rpc', ['number', 'number', 'number', 'number'], [reply.id, pointer, length, 0]));
      assert.equal(result, 0);
      admitted.delete(reply.id);
      send({category: 'delivered', id: reply.id});
    }
  }
  let running;
  parentPort.on('message', message => {
    if (message.category === 'pause') {
      const accepted = controls?.requestPause(message.sequence) ?? false;
      send({category: 'pause_requested', accepted});
    } else if (message.category === 'resume') {
      const accepted = controls?.resume(message.sequence) ?? false;
      send({category: 'resume_requested', accepted});
    } else if (message.category === 'cancel') {
      cancelled = true;
      controls?.cancel();
    } else if (message.category === 'eligible') {
      eligible = message.value;
    } else if (message.category === 'snapshot') {
      send({category: 'snapshot', count: count(), controls: controls?.snapshot() ?? null});
    } else if (message.category === 'reply') {
      assert.ok(queuedResults.length < 50);
      queuedResults.push(message);
      send({category: 'queued', id: message.id, active});
      // The single running pump owns every compiled call, including delivery.
    } else if (message.category === 'start') {
      assert.equal(running, undefined);
      running = (async () => {
        let code = await withString(message.code, (pointer, length) => invoke('ubq_eval', ['number', 'number'], [pointer, length]));
        if (code === 0) {
          let terminal = 0;
          while (terminal === 0 && !cancelled) {
            await deliverQueued();
            const pending = await invoke('ubq_has_job');
            assert.ok(pending >= 0);
            if (pending) {
              const job = await invoke('ubq_pump');
              if (job < 0) {code = -1; break;}
            }
            terminal = await invoke('ubq_settle');
            if (terminal === 0) await new Promise(resolve => setTimeout(resolve, 1));
          }
          code = terminal;
        }
        let reply = null;
        if (code === 1) {
          const pointer = await invoke('ubq_reply');
          const length = await invoke('ubq_reply_length');
          assert.ok(length <= 32 * 1024 * 1024);
          reply = JSON.parse(new TextDecoder('utf-8', {fatal: true}).decode(module.HEAPU8.slice(pointer, pointer + length)));
        }
        // Destroy is a real WASM call after the original export actually joined.
        assert.equal(active, false);
        assert.equal(await invoke('ubq_destroy'), 0);
        send({category: 'terminal', code, reply, cancelled, cooperativeDestroyed: true});
      })().catch(error => send({category: 'fixture_fault', fault: error.name, diagnostic: String(error.stack ?? error).slice(0,1200)}));
    }
  });
  const factory = (await import(pathToFileURL(path.join(workerData.directory, 'owned_runtime.mjs')).href)).default;
  module = await factory({
    wasmBinary: await readFile(path.join(workerData.directory, 'owned_runtime.wasm')),
    ownedControl: {
      owner, nonce,
      isEligible: () => eligible && !cancelled,
      onControls: value => {controls = value; if (cancelled) controls.cancel();},
      notify: message => send({...message, count: count()}),
      onRpc: message => {
        assert.equal(message.owner, owner); assert.equal(message.nonce, nonce);
        assert.ok(!admitted.has(message.id)); assert.ok(admitted.size < 50);
        admitted.add(message.id);
        send({category: 'rpc', id: message.id, tool: message.tool, arguments: JSON.parse(message.argumentsJson)});
        return true;
      },
    },
    onAbort: () => send({category: 'native_abort'}),
    print: () => send({category: 'unexpected_native_stdout'}),
    printErr: () => send({category: 'unexpected_native_stderr'}),
  });
  assert.equal(await invoke('ubq_create', ['number', 'number', 'number'], [owner, 128 * 1024 * 1024, 262144]), 0);
  counterAddress = await invoke('ubq_checkpoint_counter');
  assert.ok(counterAddress > 0 && counterAddress + 4 <= module.HEAPU8.length);
  send({category: 'ready'});
} else {
  const directory = process.env.UNBOUND_QUICKJS_ARTIFACT_DIR;
  assert.ok(directory, 'explicit detached artifact directory required');
  async function fixture(t) {
    const worker = new Worker(new URL(import.meta.url), {workerData: {directory}});
    const events = [], waits = new Set();
    let retired = false;
    worker.on('message', message => {
      assert.equal(message.owner, owner); assert.equal(message.nonce, nonce);
      assert.ok(events.length < 128, 'bounded fixture events');
      events.push(message);
      for (const wait of waits) if (wait.category === message.category || ['fixture_fault', 'native_abort', 'unexpected_native_stdout', 'unexpected_native_stderr', 'native_diagnostic'].includes(message.category)) {
        waits.delete(wait);
        if (wait.category === message.category) wait.resolve(message);
        else wait.reject(new Error(message.category + ':' + (message.diagnostic ?? message.fault ?? '')));
      }
    });
    worker.on('error', error => {for (const wait of waits) wait.reject(error); waits.clear();});
    worker.on('exit', code => {retired = true; for (const wait of waits) wait.reject(new Error('actual_worker_exit_' + code)); waits.clear();});
    const next = category => {
      const fault = events.find(message => ['fixture_fault', 'native_abort', 'unexpected_native_stdout', 'unexpected_native_stderr', 'native_diagnostic'].includes(message.category));
      if (fault) return Promise.reject(new Error(fault.category + ':' + (fault.diagnostic ?? fault.fault ?? '')));
      const prior = events.find(message => message.category === category && !message.consumed);
      if (prior) {prior.consumed = true; return Promise.resolve(prior);}
      return new Promise((resolve, reject) => waits.add({category, resolve: message => {message.consumed = true; resolve(message);}, reject}));
    };
    t.after(async () => {
      if (!retired) {worker.postMessage({category: 'cancel'}); await worker.terminate();}
      for (const wait of waits) wait.reject(new Error('fixture_retired'));
      waits.clear();
      assert.equal(retired, true);
    });
    await next('ready');
    return {worker, next, events, send: message => worker.postMessage(message)};
  }

  test('actual WASM values, typed arrays and JSON have no ambient browser or Node authority', {timeout: 10000}, async t => {
    const f = await fixture(t);
    f.send({category: 'start', code: "({answer:42,bytes:Array.from(new Uint8Array([1,2])),ambient:[typeof window,typeof document,typeof process,typeof WebAssembly,typeof Worker,typeof Module]})"});
    const terminal = await f.next('terminal');
    assert.equal(terminal.code, 1);
    assert.deepEqual(terminal.reply, {answer: 42, bytes: [1, 2], ambient: Array(6).fill('undefined')});
    assert.equal(terminal.cooperativeDestroyed, true);
  });

  test('actual guest host Promise settles original ID once through the job pump', {timeout: 10000}, async t => {
    const f = await fixture(t);
    f.send({category: 'start', code: "(async()=>{const value=await __ub_rpc('read_file',{marker:7});return value.answer;})()"});
    const call = await f.next('rpc');
    assert.equal(call.tool, 'read_file'); assert.deepEqual(call.arguments, {marker: 7});
    f.send({category: 'reply', id: call.id, value: {answer: 42}});
    assert.equal((await f.next('delivered')).id, call.id);
    assert.equal((await f.next('terminal')).reply, 42);
    assert.equal(f.events.filter(event => event.category === 'rpc').length, 1);
  });

  test('real Asyncify park stops actual interpreter checkpoints and resumes original continuation', {timeout: 10000}, async t => {
    const f = await fixture(t);
    f.send({category: 'start', code: "(async()=>{const permission=__ub_rpc('permission',{marker:1});let n=0;while(n<20000000)n++;const reply=await permission;return {n,answer:reply.answer};})()"});
    const call = await f.next('rpc');
    f.send({category: 'pause', sequence: 1});
    assert.equal((await f.next('pause_requested')).accepted, true);
    const parked = await f.next('parked');
    assert.equal(parked.asyncifyUnwound, true);
    assert.ok(parked.count > 0);
    f.send({category: 'reply', id: call.id, value: {answer: 42}});
    assert.equal((await f.next('queued')).active, true);
    await new Promise(resolve => setTimeout(resolve, 50));
    f.send({category: 'snapshot'});
    const snapshot = await f.next('snapshot');
    assert.equal(snapshot.count, parked.count);
    assert.equal(snapshot.controls.parked, true);
    assert.equal(f.events.some(event => event.category === 'delivered'), false);
    f.send({category: 'resume', sequence: 1});
    assert.equal((await f.next('resume_requested')).accepted, true);
    const terminal = await f.next('terminal');
    assert.deepEqual(terminal.reply, {n: 20000000, answer: 42});
    assert.equal(f.events.filter(event => event.category === 'rpc').length, 1);
  });

  test('cancel wakes the real held stack and joins cooperative interpreter destroy', {timeout: 10000}, async t => {
    const f = await fixture(t);
    f.send({category: 'start', code: "__ub_rpc('permission',{marker:2});while(true){}"});
    await f.next('rpc');
    f.send({category: 'pause', sequence: 1}); await f.next('pause_requested'); await f.next('parked');
    f.send({category: 'cancel'});
    const terminal = await f.next('terminal');
    assert.equal(terminal.code, -1); assert.equal(terminal.cancelled, true);
    assert.equal(terminal.cooperativeDestroyed, true);
  });

  test('actual regexp backtracking reaches the same trusted park and cancellation boundary', {timeout: 10000}, async t => {
    const f = await fixture(t);
    f.send({category: 'start', code: "__ub_rpc('permission',{marker:4});/(a+)+$/.test('a'.repeat(36)+'!')"});
    await f.next('rpc');
    f.send({category: 'pause', sequence: 1});
    assert.equal((await f.next('pause_requested')).accepted, true);
    assert.equal((await f.next('parked')).asyncifyUnwound, true);
    f.send({category: 'cancel'});
    const terminal = await f.next('terminal');
    assert.equal(terminal.code, -1);
    assert.equal(terminal.cooperativeDestroyed, true);
  });

  test('working RPC eligibility refuses a park while the original guest keeps running', {timeout: 10000}, async t => {
    const f = await fixture(t);
    f.send({category: 'eligible', value: false});
    f.send({category: 'start', code: "__ub_rpc('working',{marker:3});while(true){}"}); await f.next('rpc');
    f.send({category: 'pause', sequence: 1});
    assert.equal((await f.next('pause_requested')).accepted, false);
    f.send({category: 'snapshot'}); const before = await f.next('snapshot');
    await new Promise(resolve => setTimeout(resolve, 25));
    f.send({category: 'snapshot'}); const after = await f.next('snapshot');
    assert.ok(after.count > before.count);
    assert.equal(f.events.some(event => event.category === 'parked'), false);
    f.send({category: 'cancel'});
    assert.equal((await f.next('terminal')).code, -1);
  });
}
