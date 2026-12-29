// Trusted WebView host only. No function or object here enters the QuickJS guest.
export function installOwnedHost(bridge) {
  const MAX = 32 * 1024 * 1024, CHUNK = 49152;
  let assembly = null, worker = null, original = null, closed = false;
  let outgoing = Promise.resolve(), outSequence = 0, incomingSequence = 0;
  const urls = [];
  const encoder = new TextEncoder(), decoder = new TextDecoder('utf-8', {fatal: true});
  const fail = () => { closed = true; worker?.terminate(); };
  const b64 = bytes => {
    let value = '';
    for (let i = 0; i < bytes.length; i += 8192) value += String.fromCharCode(...bytes.subarray(i, i + 8192));
    return btoa(value);
  };
  const emit = message => {
    const bytes = encoder.encode(JSON.stringify(message));
    if (bytes.length > MAX) throw new Error('host_message_bound');
    const sequence = ++outSequence;
    outgoing = outgoing.then(async () => {
      for (let offset = 0; offset < bytes.length; offset += CHUNK) {
        await bridge({sequence, offset, total: bytes.length,
          data: b64(bytes.subarray(offset, offset + CHUNK))});
      }
    });
    return outgoing;
  };
  function blob(source) {
    const url = URL.createObjectURL(new Blob([source], {type: 'text/javascript'}));
    urls.push(url); return url;
  }
  function launch(packet) {
    if (packet.kind !== 'initialize' || worker || !Number.isInteger(packet.owner) || packet.owner <= 0 ||
        typeof packet.nonce !== 'string' || !/^[a-f0-9]{32}$/.test(packet.nonce)) throw new Error('host_owner_refused');
    original = {owner: packet.owner, nonce: packet.nonce};
    const sources = packet.sources;
    if (!sources || Object.keys(sources).length !== 7) throw new Error('host_package_refused');
    const coordinator = blob(sources['owned_job_coordinator.mjs']);
    const adapterSource = sources['owned_worker_adapter.mjs'];
    const literal = "'./owned_job_coordinator.mjs'";
    if (adapterSource.split(literal).length !== 2) throw new Error('host_import_refused');
    const adapter = blob(adapterSource.replace(literal, JSON.stringify(coordinator)));
    const runtime = blob(sources['owned_runtime.mjs']);
    const wasmBytes = Uint8Array.from(atob(packet.wasm), c => c.charCodeAt(0));
    const wasmURL = URL.createObjectURL(new Blob([wasmBytes], {type:'application/wasm'}));
    urls.push(wasmURL);
    const entry = `import factory from ${JSON.stringify(runtime)};
import {OwnedWasmWorkerAdapter} from ${JSON.stringify(adapter)};
let adapter = null, admitted = false, running = false, queue = [], bytes = 0, sequence = 0, awaiting = false;
const MAX = 33554432, enc = new TextEncoder();
function pump() { if (awaiting || !queue.length) return; awaiting = true; self.postMessage(queue[0].message); }
function emit(message) {
 const count = enc.encode(JSON.stringify(message)).length;
 if (queue.length >= 50 || bytes + count > MAX) throw new Error('worker_delivery_bound');
 queue.push({message, count}); bytes += count; pump();
}
function fault(stage='control',error=null) {
 const reason = stage === 'initialize' && error?.message === 'guest_module_integrity_refused' ? 'registry_integrity_refused' : 'trusted_worker_failed';
 emit({...original,kind:'fault',reason,stage});
}
let original = null;
self.onmessage = ({data}) => {
 if (data && data.kind === '__ack') {
  if (!awaiting || data.sequence !== sequence + 1) { fault(); return; }
  sequence++; bytes -= queue.shift().count; awaiting = false; pump(); return;
 }
 if (!data || !original && data.kind !== 'initialize') { fault(); return; }
 if (original && (data.owner !== original.owner || data.nonce !== original.nonce)) { fault(); return; }
 if (data.kind === 'initialize') {
  if (adapter || admitted) { fault(); return; }
  original = {owner:data.owner,nonce:data.nonce};
  // No later worker can fetch code, create another worker, or use a native bridge.
  self.fetch = self.XMLHttpRequest = self.WebSocket = self.Worker = self.SharedWorker = self.importScripts = undefined;
  try {
   const wasm = Uint8Array.from(atob(data.wasm), c => c.charCodeAt(0));
   const ownedFactory = options => factory({...options,locateFile:name => {
    if (name !== 'owned_runtime.wasm') throw new Error('worker_artifact_path_refused');
    return data.wasmURL;
   }});
   adapter = new OwnedWasmWorkerAdapter({factory:ownedFactory,wasmBinary:wasm,owner:data.owner,nonce:data.nonce,emit,guestModules:data.guestModules});
   adapter.initialize().then(() => { admitted = true; }, error => fault('initialize',error));
  } catch (error) { fault('factory',error); }
  return;
 }
 if (!admitted) { fault(); return; }
 try {
  if (data.kind === 'run') {
   if (running) { fault(); return; }
   running = true;
   adapter.runRequest(data.request).then(() => {}, error => fault('run',error)); return;
  }
  // runRequest holds its original continuation; controls remain serviceable.
  adapter.receive(data);
 } catch (_) { fault(); }
};`;
    worker = new Worker(blob(entry), {type: 'module'});
    worker.onmessage = ({data}) => {
      if (closed || !data || data.owner !== original.owner || data.nonce !== original.nonce) { fail(); return; }
      const sequence = outSequence + 1;
      emit(data).then(() => {
        if (!closed) worker?.postMessage({kind: '__ack', sequence});
      }, fail);
    };
    worker.onerror = () => {
      if (!closed) emit({...original,kind:'fault',reason:'trusted_worker_failed',stage:'worker_module'}).catch(fail);
    };
    worker.postMessage({...original,kind:'initialize',wasm:packet.wasm,wasmURL,guestModules:packet.guestModules});
  }
  window.__ubOwnedReceive = async frame => {
    if (closed || !Number.isInteger(frame.sequence) || frame.sequence !== incomingSequence + 1 ||
        !Number.isInteger(frame.total) || frame.total < 1 || frame.total > MAX ||
        !Number.isInteger(frame.offset) || typeof frame.data !== 'string' || frame.data.length > 65536) throw new Error('host_frame_refused');
    const chunk = Uint8Array.from(atob(frame.data), c => c.charCodeAt(0));
    if (!assembly) {
      if (frame.offset !== 0) throw new Error('host_frame_refused');
      assembly = {total:frame.total,bytes:new Uint8Array(frame.total),offset:0};
    }
    if (frame.total !== assembly.total || frame.offset !== assembly.offset || chunk.length < 1 ||
        frame.offset + chunk.length > frame.total) throw new Error('host_frame_refused');
    assembly.bytes.set(chunk,frame.offset); assembly.offset += chunk.length;
    if (assembly.offset !== assembly.total) return;
    const packet = JSON.parse(decoder.decode(assembly.bytes)); assembly = null; incomingSequence++;
    if (!worker) { launch(packet); return; }
    if (packet.owner !== original.owner || packet.nonce !== original.nonce) throw new Error('host_owner_refused');
    worker.postMessage(packet);
  };
  window.__ubOwnedClose = async () => {
    closed = true; assembly = null;
    // This stops future delivery, but terminate() has no native-thread join.
    worker?.terminate(); await outgoing;
    for (const url of urls) URL.revokeObjectURL(url);
    urls.length = 0;
    return {cooperativeOnly:true,nativeRetired:false};
  };
}
