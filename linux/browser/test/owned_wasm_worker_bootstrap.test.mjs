// Actual Chromium module Worker. No Node Worker or transport substitute.
import assert from 'node:assert/strict';
import { randomBytes, createHash } from 'node:crypto';
import { spawn } from 'node:child_process';
import { constants, openSync, closeSync, fstatSync, statSync, readlinkSync,
  readFileSync, writeFileSync, renameSync, existsSync } from 'node:fs';
import { basename, dirname, isAbsolute, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { createInterface } from 'node:readline';
import test from 'node:test';
import { CodeProcessOwner, processBirth } from '../code_process_owner.mjs';

const SELF = fileURLToPath(import.meta.url);
const ROOT = resolve(dirname(SELF), '../../..');
const ASSETS = resolve(ROOT, 'assets/agent_code/quickjs');
const PROFILE = '37176bbf8d957652e22bdfe0525fdd9859d12d1e78b18e2d1e368d3fac589be6';
const delay = ms => new Promise(done => setTimeout(done, ms));
const request = (code, fields = {}) => ({ code, rpc: true, inputs: [], pdf: false, xlsx: false, stdlib: false, ...fields });
const captureObservers = new WeakMap();

function independentCaptureObserver(receipt, executable = process.execPath) {
  const observer = spawn(executable, [SELF, 'capture-owner-child'],
    { env: { PATH: '/usr/bin:/bin', LANG: 'C.UTF-8' }, stdio: ['pipe', 'pipe', 'ignore'] });
  const lines = createInterface({ input: observer.stdout });
  const messages = [], waiting = [];
  let ended = false, spawnFailure;
  observer.stdin.on('error', () => {
    for (const done of waiting.splice(0)) done({ type: 'observer_pipe_fault' });
  });
  lines.on('line', line => {
    let message;
    try { assert.ok(Buffer.byteLength(line) <= 8192); message = JSON.parse(line); }
    catch { message = { type: 'observer_protocol_fault' }; observer.kill('SIGKILL'); }
    if (waiting.length) waiting.shift()(message); else messages.push(message);
  });
  const joined = new Promise((done, fail) => {
    observer.once('error', error => {
      spawnFailure = error; ended = true;
      for (const done of waiting.splice(0)) done({ type: 'observer_spawn_failed' });
    });
    observer.once('close', code => {
      ended = true; for (const done of waiting.splice(0)) done({ type: 'observer_ended' });
      if (spawnFailure) fail(spawnFailure); else done(code);
    });
  });
  // Own early spawn rejection immediately; cleanup still awaits the original.
  joined.catch(() => {});
  const next = async () => {
    const pending = messages.length ? Promise.resolve(messages.shift()) : ended
      ? Promise.resolve({ type: 'observer_ended' }) : new Promise(done => waiting.push(done));
    let timer;
    try {
      return await Promise.race([pending, new Promise((_, fail) => {
        timer = setTimeout(() => fail(new Error('original_capture_observer_deadline')), 5000);
      })]);
    } finally { clearTimeout(timer); }
  };
  const close = async () => {
    let proved = false;
    try {
      if (spawnFailure) throw spawnFailure;
      observer.stdin.write(JSON.stringify({ type: 'retire' }) + '\n');
      const result = await next(); assert.equal(result.type, 'retired');
      assert.ok(['originalPopulatedZero', 'originalInodeRemoved'].includes(result.proof));
      proved = true;
    } finally {
      observer.stdin.end(); if (!proved) observer.kill('SIGKILL');
      const code = await joined; if (proved) assert.equal(code, 0);
    }
  };
  return { close, get spawnFailed() { return !!spawnFailure; }, capture: async () => {
    if (spawnFailure) throw spawnFailure;
    observer.stdin.write(JSON.stringify({ type: 'capture', receipt }) + '\n');
    const result = await next();
    if (spawnFailure) throw spawnFailure;
    assert.equal(result.type, 'captured'); return result;
  } };
}


if (process.argv[2] === 'capture-owner-child') {
  // Independently pin the actual guardian FD, outside its native child cgroup.
  // CI does not have the historical /opt namespace or an external ack daemon.
  const input = createInterface({ input: process.stdin });
  let fd, receipt, completed = false;
  const publish = value => process.stdout.write(JSON.stringify(value) + '\n');
  const identity = descriptor => {
    const st = fstatSync(descriptor, { bigint: true });
    return { dev: String(st.dev), ino: String(st.ino) };
  };
  input.on('line', line => {
    try {
      assert.ok(Buffer.byteLength(line) <= 8192);
      const message = JSON.parse(line);
      if (message.type === 'capture') {
        assert.equal(receipt, undefined); receipt = message.receipt;
        assert.equal(processBirth(receipt.guardianPid), receipt.guardianBirth);
        fd = openSync(`/proc/${receipt.guardianPid}/fd/${receipt.directoryFd}`,
          constants.O_RDONLY | constants.O_DIRECTORY);
        assert.deepEqual(identity(fd), { dev: receipt.dev, ino: receipt.ino });
        const current = statSync(receipt.cgroup, { bigint: true });
        assert.equal(String(current.dev), receipt.dev); assert.equal(String(current.ino), receipt.ino);
        assert.equal(processBirth(receipt.guardianPid), receipt.guardianBirth);
        assert.equal(processBirth(receipt.mainPid), receipt.mainBirth);
        const actualCaps = Object.fromEntries(['memory.max', 'memory.swap.max', 'pids.max']
          .map(name => [name, readFileSync(`/proc/self/fd/${fd}/${name}`, 'utf8').trim()]));
        assert.deepEqual(actualCaps, { 'memory.max': '2147483648', 'memory.swap.max': '0', 'pids.max': '128' });
        const births = readFileSync(`/proc/self/fd/${fd}/cgroup.procs`, 'utf8').trim().split('\n')
          .filter(Boolean).map(value => {
            const pid = Number(value), birth = processBirth(pid);
            assert.ok(readFileSync(`/proc/${pid}/cgroup`, 'utf8').split('\n')
              .includes(`0::${receipt.cgroup.slice('/sys/fs/cgroup'.length)}`));
            assert.equal(processBirth(pid), birth); return { pid, birth };
          });
        assert.ok(births.some(value => value.pid === receipt.mainPid && value.birth === receipt.mainBirth));
        publish({ type: 'captured', unit: receipt.unit, invocation: receipt.invocation,
          dev: receipt.dev, ino: receipt.ino, actualCaps, originalGuardianFdPinned: true });
      } else {
        assert.equal(message.type, 'retire'); assert.notEqual(fd, undefined);
        assert.deepEqual(identity(fd), { dev: receipt.dev, ino: receipt.ino });
        const current = statSync(receipt.cgroup, { bigint: true, throwIfNoEntry: false });
        let proof;
        if (current) {
          assert.equal(String(current.dev), receipt.dev); assert.equal(String(current.ino), receipt.ino);
          assert.match(readFileSync(`/proc/self/fd/${fd}/cgroup.events`, 'utf8'), /^populated 0$/m);
          proof = 'originalPopulatedZero';
        } else {
          assert.equal(readlinkSync(`/proc/self/fd/${fd}`), receipt.cgroup + ' (deleted)');
          proof = 'originalInodeRemoved';
        }
        completed = true; closeSync(fd); fd = undefined;
        publish({ type: 'retired', proof }); input.close(); process.stdin.destroy();
      }
    } catch {
      if (fd !== undefined) closeSync(fd);
      fd = undefined; publish({ type: 'capture_fault' }); process.exitCode = 1;
      input.close(); process.stdin.destroy();
    }
  });
  input.on('close', () => { if (fd !== undefined) closeSync(fd); if (!completed) process.exitCode = 1; });
} else if (process.argv[2] === 'worker-host-child') {
  assert.ok(isAbsolute(process.argv[3]));
  assert.equal(basename(process.argv[3]), 'index.mjs');
  assert.equal(basename(dirname(process.argv[3])), 'playwright-core');
  assert.equal(JSON.parse(readFileSync(resolve(dirname(process.argv[3]), 'package.json'))).version, '1.63.0');
  const { chromium } = await import(pathToFileURL(process.argv[3]).href);
  const input = createInterface({ input: process.stdin });
  let browser, page, closing, readySeen = false, tail = Promise.resolve();
  const publish = value => new Promise((done, fail) => process.stdout.write(JSON.stringify(value) + '\n', error => error ? fail(error) : done()));
  const close = () => closing ??= Promise.resolve().then(async () => {
    input.close();
    await tail.catch(() => {}); // Same operation publishes categorical refusal.
    await browser?.close();
  });
  process.on('SIGTERM', () => close().then(() => process.exit(0), () => process.exit(1)));
  input.on('close', () => close().then(() => process.exit(0), () => process.exit(1)));
  input.on('line', line => {
    tail = tail.then(async () => {
      const command = JSON.parse(line);
      if (command.action === 'start') {
        assert.equal(browser, undefined);
        browser = await chromium.launch({ executablePath: command.chromium, chromiumSandbox: true, headless: true });
        const context = await browser.newContext({ offline: true, serviceWorkers: 'block', acceptDownloads: false });
        context.on('requestfailed', request => {
          if (!readySeen) publish({type:'pre_ready_diagnostic',name:'RequestFailed',message:(request.url().startsWith('blob:') ? 'blob:' : 'other:') + String(request.failure()?.errorText).slice(0,480)}).catch(() => {});
        });
        await context.route('**/*', route => {
          if (!readySeen) publish({type:'pre_ready_diagnostic',name:'RouteChecked',message:route.request().url().startsWith('blob:') ? 'blob' : 'other'}).catch(() => {});
          if (route.request().url() === 'https://unboundchat-owned-code.invalid/' &&
              route.request().resourceType() === 'document') {
            return route.fulfill({status:200,contentType:'text/html',body:command.html});
          }
          return route.abort();
        });
        page = await context.newPage();
        const diagnostic = (name, message) => {
          if (!readySeen) return publish({type:'pre_ready_diagnostic',name:String(name).slice(0,32),message:String(message).slice(0,500)});
        };
        page.on('pageerror', error => { diagnostic(error.name,error.message)?.catch(() => {}); });
        page.on('console', message => { if (message.type() === 'error') diagnostic('ConsoleError',message.text())?.catch(() => {}); });
        page.on('worker', () => { publish({type:'native_worker_created'}).catch(() => {}); });
        const diagnosticSession = await context.newCDPSession(page);
        await diagnosticSession.send('Log.enable');
        diagnosticSession.on('Log.entryAdded', ({entry}) => {
          if (entry.level === 'error') diagnostic('ChromiumLog',entry.text)?.catch(() => {});
        });
        await page.exposeFunction('ownedDiagnostic', diagnostic);
        await page.exposeFunction('ownedFrame', frame => {
          if (frame.offset === 0 && Buffer.from(frame.data,'base64').length === frame.total) {
            const original = JSON.parse(Buffer.from(frame.data,'base64').toString('utf8'));
            if (original.kind === 'ready') readySeen = true;
          }
          return publish({ type: 'frame', frame });
        });
        await page.goto('https://unboundchat-owned-code.invalid/');
        await page.waitForFunction(() => typeof window.__ubOwnedReceive === 'function');
        await publish({ type: 'host_ready' });
      } else if (command.action === 'frame') {
        await page.evaluate(frame => window.__ubOwnedReceive(frame), command.frame);
      } else if (command.action === 'cooperative_close') {
        const result = await page.evaluate(() => window.__ubOwnedClose());
        await publish({ type: 'cooperative_close', result });
      } else throw new Error('fixture_command_refused');
    });
    tail.catch(() => publish({ type: 'fixture_fault' })).catch(() => close());
  });
} else {
  assert.equal(process.platform, 'linux', 'explicit physical Linux qualification required');
  assert.equal(process.env.UNBOUND_TEST_CODE_OWNER, '1', 'no implicit native launch');
  const chromium = process.env.UNBOUND_TEST_CHROMIUM;
  assert.ok(chromium?.startsWith('/'), 'pinned absolute original Chromium required');
  const playwrightEntry = resolve(process.env.UNBOUND_TEST_DRIVER
    ? dirname(process.env.UNBOUND_TEST_DRIVER) : resolve(ROOT, 'linux/browser'),
  'node_modules/playwright-core/index.mjs');
  const proof = JSON.parse(readFileSync(resolve(ASSETS, 'profile.json'), 'utf8'));
  assert.equal(proof.profile, PROFILE);
  const files = Object.fromEntries(Object.entries(proof.files).map(([name, entry]) => {
    const data = readFileSync(resolve(ASSETS, name));
    assert.equal(data.length, entry.bytes);
    assert.equal(createHash('sha256').update(data).digest('hex'), entry.sha256);
    return [name, data];
  }));
  const guestModules = proof.guestRegistry.map(entry => {
    const data = readFileSync(resolve(ROOT, entry.asset));
    assert.equal(data.length, entry.bytes);
    assert.equal(createHash('sha256').update(data).digest('hex'), entry.sha256);
    return { name: entry.name, source: data.toString('utf8') };
  });
  const bootstrap = files['worker_bootstrap.mjs'].toString('utf8').replace('export function', 'function');
  assert.ok(!bootstrap.includes('</script'));
  const html = `<!doctype html><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline' 'wasm-unsafe-eval' blob:; worker-src blob:; connect-src 'none'"><script type="module">
// Diagnostic listener only; Reflect.construct still creates the REAL Worker.
const ActualWorker = Worker;
window.Worker = new Proxy(ActualWorker,{construct(target,args){
 const original = Reflect.construct(target,args);
 original.addEventListener('error',event => {window.ownedDiagnostic(event.error?.name ?? 'WorkerError',event.message).catch(()=>{});});
 return original;
}});
${bootstrap}\ninstallOwnedHost(frame => window.ownedFrame(frame));</script>`;

  async function captureReady(owner) {
    const receipt = owner.receipt;
    const dir = process.env.UNBOUND_TEST_CODE_OWNER_CAPTURE_DIR;
    const actualCaps = Object.fromEntries(['memory.max', 'memory.swap.max', 'pids.max'].map(name => [name, owner.kernel(name)]));
    assert.deepEqual(actualCaps, { 'memory.max': '2147483648', 'memory.swap.max': '0', 'pids.max': '128' });
    const births = owner.kernel('cgroup.procs').split('\n').filter(Boolean).map(value => {
      const pid = Number(value), birth = processBirth(pid);
      assert.ok(readFileSync(`/proc/${pid}/cgroup`, 'utf8').split('\n').includes(`0::${receipt.cgroup.slice('/sys/fs/cgroup'.length)}`));
      assert.equal(processBirth(pid), birth); return { pid, birth };
    });
    if (!dir) {
      const observer = independentCaptureObserver(receipt);
      captureObservers.set(owner, observer.close);
      const result = await observer.capture();
      assert.equal(result.unit, receipt.unit); assert.equal(result.invocation, receipt.invocation);
      assert.equal(result.dev, receipt.dev); assert.equal(result.ino, receipt.ino);
      assert.equal(result.originalGuardianFdPinned, true); assert.deepEqual(result.actualCaps, actualCaps);
      return;
    }
    const marker = `${dir}/${receipt.nonce}-ready.json`;
    writeFileSync(marker + '.writing', JSON.stringify({ proof: 'code-owner-ready', receipt, actualCaps, births }));
    renameSync(marker + '.writing', marker);
    const limit = performance.now() + 5000, ack = `${dir}/${receipt.nonce}-ack.json`;
    while (!existsSync(ack)) {
      if (performance.now() >= limit) throw new Error('original_capture_ack_unavailable');
      await delay(10);
    }
    const result = JSON.parse(readFileSync(ack, 'utf8'));
    assert.equal(result.unit, receipt.unit); assert.equal(result.invocation, receipt.invocation);
    assert.equal(result.dev, receipt.dev); assert.equal(result.ino, receipt.ino);
    assert.equal(result.originalGuardianFdPinned, true); assert.deepEqual(result.actualCaps, actualCaps);
  }

  async function fixture(t, { tamper = false } = {}) {
    const nonce = randomBytes(16).toString('hex'), ownerId = 7;
    const events = [], waiting = new Set();
    let assembly = null, incoming = 0, outgoing = 0, started = false, retired = false;
    function event(value) {
      assert.ok(events.length < 512, 'bounded fixture events'); events.push(value);
      if (value.kind === 'pre_ready_diagnostic') {
        assert.ok(value.name.length <= 32 && value.message.length <= 500);
        process.stdout.write('# synthetic trusted pre-READY '+JSON.stringify(value)+'\n');
      }
      for (const wait of [...waiting]) {
        if (value.kind === wait.kind) { waiting.delete(wait); value.used = true; wait.done(value); }
        else if (['fault', 'fixture_fault', 'owner_fault'].includes(value.kind)) {
          waiting.delete(wait); wait.fail(new Error('actual_worker_fixture_fault_'+String(value.stage ?? value.type)+'_'+String(value.reason ?? 'unavailable')));
        }
      }
    }
    const next = kind => {
      const prior = events.find(value => value.kind === kind && !value.used);
      if (prior) { prior.used = true; return Promise.resolve(prior); }
      if (events.some(value => ['fault', 'fixture_fault', 'owner_fault'].includes(value.kind))) return Promise.reject(new Error('actual_worker_fixture_fault'));
      return new Promise((done, fail) => waiting.add({ kind, done, fail }));
    };
    const owner = new CodeProcessOwner({ nonce, lifetimeMs: 40000, sandbox: SELF,
      sandboxArgs: ['worker-host-child', playwrightEntry], afterReady: captureReady, emit: value => {
        if (value.channel === 'owner') {
          if (value.event === 'retired') retired = true;
          if (['revoked', 'unknown'].includes(value.event)) event({ kind: 'owner_fault' });
          return;
        }
        const data = value.data;
        if (data.type !== 'frame') { event({ kind: data.type, ...data }); return; }
        const f = data.frame;
        assert.equal(f.sequence, incoming + 1); assert.ok(f.total > 0 && f.total <= 33554432);
        assert.ok(f.data.length <= 65536); const bytes = Buffer.from(f.data, 'base64');
        if (!assembly) { assert.equal(f.offset, 0); assembly = { total: f.total, chunks: [], offset: 0 }; }
        assert.equal(f.total, assembly.total); assert.equal(f.offset, assembly.offset);
        assembly.chunks.push(bytes); assembly.offset += bytes.length; assert.ok(assembly.offset <= assembly.total);
        if (assembly.offset !== assembly.total) return;
        const message = JSON.parse(Buffer.concat(assembly.chunks).toString('utf8')); assembly = null; incoming++;
        assert.equal(message.owner, ownerId); assert.equal(message.nonce, nonce); event(message);
      } });
    t.after(async () => {
      try {
        await owner.close(); assert.equal(retired, true); assert.equal(owner.retired, true);
        assert.equal(owner.births.size, 0); assert.equal(owner.fd, null);
      } finally {
        try { await captureObservers.get(owner)?.(); }
        finally {
          for (const wait of waiting) wait.fail(new Error('actual_original_owner_retired'));
          waiting.clear();
        }
      }
    });
    await owner.start();
    function command(fields) {
      owner.send(started ? { type: 'tool_rpc_result', ...fields } : { id: 1, code: 'trusted_worker_fixture', ...fields });
      started = true;
    }
    command({ action: 'start', html, chromium }); await next('host_ready');
    function send(fields) {
      const bytes = Buffer.from(JSON.stringify({ owner: ownerId, nonce, ...fields })), sequence = ++outgoing;
      assert.ok(bytes.length <= 33554432);
      for (let offset = 0; offset < bytes.length; offset += 49152) command({ action: 'frame', frame: {
        sequence, offset, total: bytes.length, data: bytes.subarray(offset, offset + 49152).toString('base64') } });
    }
    const modules = guestModules.map(entry => ({ ...entry }));
    if (tamper) modules[0].source = 'X' + modules[0].source.slice(1);
    send({ kind: 'initialize', wasm: files['owned_runtime.wasm'].toString('base64'),
      sources: Object.fromEntries(Object.entries(files).filter(([name]) => name !== 'owned_runtime.wasm' && name !== 'worker_bootstrap.mjs').map(([name, data]) => [name, data.toString('utf8')])), guestModules: modules });
    if (!tamper) { const ready = await next('ready'); assert.equal(ready.guestAbi, 1); assert.equal(ready.guestProfile, PROFILE); }
    return { send, next, events, cooperativeClose: () => { command({ action: 'cooperative_close' }); return next('cooperative_close'); } };
  }

  async function execute(t, original) {
    const f = await fixture(t); f.send({ kind: 'run', request: original });
    const terminal = await f.next('terminal');
    assert.equal(terminal.status, 1); assert.equal(terminal.cancelled, false); assert.equal(terminal.cooperativeDestroyed, true);
    return terminal.reply;
  }
  const native = { timeout: 30000 };
  test('capture observer owns early spawn failure and surfaces it at cleanup', async () => {
    const executable = resolve(ROOT, 'linux/browser/test/fixtures/missing-capture-node');
    assert.equal(existsSync(executable), false);
    const unhandled = [];
    const observeUnhandled = error => unhandled.push(error);
    process.on('unhandledRejection', observeUnhandled);
    const observer = independentCaptureObserver({}, executable);
    const capture = observer.capture();
    capture.catch(() => {}); // Preserve original rejection for the later assertion.
    try {
      await assert.rejects(capture, { code: 'ENOENT' });
      await new Promise(done => setImmediate(done)); // Cleanup follows the actual error.
      assert.equal(observer.spawnFailed, true);
      assert.deepEqual(unhandled, []);
      await assert.rejects(observer.close(), { code: 'ENOENT' });
      assert.deepEqual(unhandled, []);
    } finally { process.removeListener('unhandledRejection', observeUnhandled); }
  });
  test('real module Worker runs exact profile without guest DOM/network/native exports', native, async t => {
    const reply = await execute(t, request("return {value:42,ambient:['window','document','fetch','Worker','WebAssembly','Module','__ub_rpc'].map(n=>typeof globalThis[n])};"));
    assert.equal(reply.ok, true); assert.deepEqual(reply.result, { value: 42, ambient: Array(7).fill('undefined') });
  });
  test('actual module Worker preserves original Unicode/stdlib corpus', native, async t => {
    const entry = JSON.parse(readFileSync(resolve(ROOT, 'tool/agent_code/quickjs_wasm/guest_parity_corpus.json'))).cases[0];
    const reply = await execute(t, request(entry.code, { stdlib: true }));
    assert.equal(reply.ok, true); assert.deepEqual(reply.result, entry.expected);
  });
  test('actual module Worker loads original SheetJS and produces real XLSX', native, async t => {
    const reply = await execute(t, request("const b=XLSX.utils.book_new();XLSX.utils.book_append_sheet(b,XLSX.utils.aoa_to_sheet([['Name','Value'],['Ž💩',7]]),'Data');const bytes=XLSX.write(b,{type:'array',bookType:'xlsx'});const r=XLSX.read(bytes,{type:'array'});return {rows:XLSX.utils.sheet_to_json(r.Sheets.Data,{header:1}),magic:[...new Uint8Array(bytes).slice(0,2)]};", { xlsx: true }));
    assert.equal(reply.ok, true); assert.deepEqual(reply.result, { rows: [['Name', 'Value'], ['Ž💩', 7]], magic: [80, 75] });
  });
  function pdfBytes() {
    const stream = 'BT /F1 12 Tf 72 720 Td (Hello PDF) Tj ET';
    const objects = ['<< /Type /Catalog /Pages 2 0 R >>','<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
      '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>',
      '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>', `<< /Length ${Buffer.byteLength(stream)} >>\nstream\n${stream}\nendstream`];
    let text = '%PDF-1.4\n'; const offsets = [];
    objects.forEach((object, index) => { offsets.push(Buffer.byteLength(text)); text += `${index + 1} 0 obj\n${object}\nendobj\n`; });
    const xref = Buffer.byteLength(text);
    text += 'xref\n0 6\n0000000000 65535 f \n' + offsets.map(value => `${String(value).padStart(10, '0')} 00000 n \n`).join('') + `trailer\n<< /Size 6 /Root 1 0 R >>\nstartxref\n${xref}\n%%EOF\n`;
    return Buffer.from(text);
  }
  test('actual module Worker original PDF parses text and joins document destroy', native, async t => {
    const data = pdfBytes();
    const reply = await execute(t, request("const doc=await PDFJS.getDocument({data:await ub.readBytes('a.pdf')}).promise;try{const page=await doc.getPage(1);const text=await page.getTextContent();return {version:PDFJS.version,text:text.items.map(x=>x.str).join('')};}finally{await doc.destroy();}", { pdf: true, inputs: [{ name: 'a.pdf', mime_type: 'application/pdf', bytes: data.length, base64: data.toString('base64') }] }));
    assert.equal(reply.ok, true); assert.deepEqual(reply.result, { version: '5.6.205', text: 'Hello PDF' });
  });
  test('real Worker original held RPC settles once through original reply ID', native, async t => {
    const f = await fixture(t); f.send({ kind: 'run', request: request("return await tools.read_file({path:'fixture'});") });
    const rpc = await f.next('rpc'); assert.equal(rpc.tool, 'read_file');
    assert.equal(f.events.some(value => value.kind === 'terminal'), false);
    f.send({ kind: 'reply', id: rpc.id, value: { text: 'original' }, rejected: false });
    const terminal = await f.next('terminal'); assert.equal(terminal.reply.ok, true); assert.deepEqual(terminal.reply.result, { text: 'original' });
    assert.equal(f.events.filter(value => value.kind === 'rpc').length, 1);
  });
  test('real Worker Stop destroys continuation and refuses late original RPC debt', native, async t => {
    const f = await fixture(t); f.send({ kind: 'run', request: request("return await tools.read_file({path:'held'});") });
    const rpc = await f.next('rpc'); f.send({ kind: 'cancel' });
    const terminal = await f.next('terminal'); assert.equal(terminal.cancelled, true); assert.equal(terminal.cooperativeDestroyed, true);
    f.send({ kind: 'reply', id: rpc.id, value: { text: 'late' }, rejected: false });
    assert.equal((await f.next('fault')).reason, 'trusted_worker_failed');
    assert.equal(f.events.filter(value => value.kind === 'terminal').length, 1);
  });
  test('real C registry check refuses changed module before READY/user admission', native, async t => {
    const f = await fixture(t, { tamper: true }); const failure = await f.next('fault');
    assert.equal(failure.reason, 'registry_integrity_refused'); assert.equal(failure.stage, 'initialize');
    assert.equal(f.events.some(value => ['ready', 'rpc', 'terminal'].includes(value.kind)), false);
  });
  test('real Worker cooperative close cannot claim native retirement', native, async t => {
    const f = await fixture(t); const closed = await f.cooperativeClose();
    assert.deepEqual(closed.result, { cooperativeOnly: true, nativeRetired: false });
    // The independent original Linux owner closes/joins the entire graph in
    // t.after. This result itself is deliberately not a physical exit receipt.
  });
}
