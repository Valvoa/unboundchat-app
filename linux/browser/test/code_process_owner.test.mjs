import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { readFileSync, existsSync, readlinkSync, writeFileSync, renameSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, resolve } from 'node:path';
import { createInterface } from 'node:readline';
import test from 'node:test';
// Qualification can exercise the installed guardian with the bundle's Node.
const { CodeProcessOwner, processBirth, validFixedPdfInput } = await import(
  process.env.UNBOUND_TEST_CODE_GUARDIAN || '../code_process_owner.mjs');

const SELF = fileURLToPath(import.meta.url);
const GUARDIAN = process.env.UNBOUND_TEST_CODE_GUARDIAN ||
  resolve(dirname(SELF), '../code_process_owner.mjs');
const delay = ms => new Promise(resolve => setTimeout(resolve, ms));
const deferred = () => { let resolve; const promise = new Promise(done => { resolve = done; }); return { promise, resolve }; };
async function until(predicate) {
  const limit = performance.now() + 15000;
  while (!predicate()) {
    if (performance.now() > limit) throw new Error('expected fixture phase not reached');
    await delay(10);
  }
}
function alive(birth) {
  try { return processBirth(birth.pid) === birth.birth; } catch { return false; }
}
function fixtureEnvironment() {
  const capture = process.env.UNBOUND_TEST_CODE_OWNER_CAPTURE_DIR;
  return { PATH: '/usr/bin:/bin', LANG: 'C.UTF-8',
    ...(process.env.UNBOUND_TEST_CODE_GUARDIAN ?
      { UNBOUND_TEST_CODE_GUARDIAN: process.env.UNBOUND_TEST_CODE_GUARDIAN } : {}),
    ...(capture ? { UNBOUND_TEST_CODE_OWNER_CAPTURE_DIR: capture } : {}) };
}
async function captureReady(receipt) {
  const capture = process.env.UNBOUND_TEST_CODE_OWNER_CAPTURE_DIR;
  if (!capture) return;
  const actualCaps = Object.fromEntries(['memory.max', 'memory.swap.max', 'pids.max']
    .map(name => [name, readFileSync(`${receipt.cgroup}/${name}`, 'utf8').trim()]));
  assert.deepEqual(actualCaps, { 'memory.max': '2147483648', 'memory.swap.max': '0', 'pids.max': '128' });
  const births = readFileSync(`${receipt.cgroup}/cgroup.procs`, 'utf8').trim().split('\n')
    .filter(Boolean).map(text => {
      const pid = Number(text), birth = processBirth(pid);
      assert.ok(readFileSync(`/proc/${pid}/cgroup`, 'utf8').split('\n')
        .includes(`0::${receipt.cgroup.slice('/sys/fs/cgroup'.length)}`));
      assert.equal(processBirth(pid), birth);
      return { pid, birth };
    });
  const marker = `${capture}/${receipt.nonce}-ready.json`;
  writeFileSync(marker + '.writing', JSON.stringify({ proof: 'code-owner-ready', receipt, actualCaps, births }));
  renameSync(marker + '.writing', marker);
  const ack = `${capture}/${receipt.nonce}-ack.json`;
  await until(() => existsSync(ack));
  const text = readFileSync(ack, 'utf8'); assert.ok(text.length <= 8192);
  const actual = JSON.parse(text);
  assert.equal(actual.unit, receipt.unit); assert.equal(actual.invocation, receipt.invocation);
  assert.equal(actual.dev, receipt.dev); assert.equal(actual.ino, receipt.ino);
  assert.deepEqual(actual.actualCaps, actualCaps); assert.equal(actual.originalGuardianFdPinned, true);
}
function fixtureOwner(emit, options = {}) {
  return new CodeProcessOwner({ nonce: randomBytes(16).toString('hex'), lifetimeMs: 40000,
    emit, sandbox: SELF, sandboxArgs: ['child'], afterReady: owner => captureReady(owner.receipt), ...options });
}

function fixedInput() {
  return { id: 1, type: 'fixed_pdf', bytes: 3, base64: 'AQID', chromium: '/fixed/chromium',
    parser: 'fixed', pdf: 'bundled', pdfWorker: 'bundled' };
}

if (process.argv[2] === 'finite-child') {
  const input = createInterface({ input: process.stdin });
  input.once('line', () => process.exit(0));
} else if (process.argv[2] === 'child') {
  // Real inherited descendant and sustained CPU/heartbeat work, not a JS
  // suspension shim. Its lifetime ends only via the owner kernel scope.
  const descendant = spawn(process.execPath, [SELF, 'descendant'], {
    stdio: ['ignore', 'ignore', 'ignore'], env: { PATH: '/usr/bin:/bin', LANG: 'C.UTF-8' },
  });
  let tick = 0;
  const timer = setInterval(() => {
    let n = 0; for (let i = 0; i < 100000; i++) n += i;
    process.stdout.write(JSON.stringify({ tick: ++tick, descendant: descendant.pid, n }) + '\n');
  }, 10);
  const input = createInterface({ input: process.stdin });
  input.on('line', () => process.stdout.write(JSON.stringify({ channel: 'owner', event: 'retired', forged: true }) + '\n'));
  process.on('SIGTERM', () => { clearInterval(timer); process.exit(0); });
} else if (process.argv[2] === 'descendant') {
  setInterval(() => { let n = 0; for (let i = 0; i < 100000; i++) n += i; }, 5);
} else if (process.argv[2] === 'held-guardian') {
  const release = deferred();
  let outputAlive = true;
  const owner = fixtureOwner(value => { if (outputAlive) process.stdout.write(JSON.stringify(value) + '\n'); }, {
    nonce: process.argv[3],
    afterSpawn: async current => {
      process.stdout.write(JSON.stringify({event:'held-launch',unit:current.unit,
        guardianPid:process.pid,guardianBirth:processBirth(process.pid),
        wrapperPid:current.wrapper.pid,wrapperBirth:processBirth(current.wrapper.pid)}) + '\n');
      await release.promise;
    },
  });
  const finish = () => {
    const closing = owner.close();
    release.resolve();
    closing.then(() => { process.stdin.destroy(); }, () => { process.exitCode=1;process.stdin.destroy(); });
  };
  process.stdout.on('error', () => { outputAlive=false;finish(); });
  process.stderr.on('error', () => {});
  process.stdin.once('end',finish);
  owner.start().catch(() => { process.exitCode=1;finish(); });
} else if (process.argv[2] === 'held-parent') {
  const guardian = spawn(process.execPath, [SELF,'held-guardian',process.argv[3]],
    {stdio:['pipe','pipe','pipe'],env:fixtureEnvironment()});
  const lines=createInterface({input:guardian.stdout});
  lines.on('line',line=>process.stdout.write(line+'\n'));
  guardian.stderr.resume();
  guardian.once('close',code=>{process.exitCode=code;});
} else if (process.argv[2] === 'parent') {
  const guardian = spawn(process.execPath, [GUARDIAN, 'run', process.argv[3], '40000'],
    { env: fixtureEnvironment(), stdio: ['pipe', 'pipe', 'pipe'] });
  const lines = createInterface({ input: guardian.stdout });
  const readyWork = [];
  lines.on('line', line => {
    const message = JSON.parse(line);
    if (message.event === 'ready') {
      const admitted = captureReady(message.receipt).then(() => {
      guardian.stdin.write(JSON.stringify({type:'input',data:{id:1,inputs:[],chromium:process.argv[4],rpc:false,
        code:'while(true){await new Promise(r=>setTimeout(r,10));}'}}) + '\n');
      process.stdout.write(JSON.stringify(message) + '\n');
      });
      readyWork.push(admitted);
      admitted.catch(() => { guardian.stdin.end(); process.exitCode = 1; });
    }
  });
  guardian.stderr.resume();
  guardian.once('close', async code => {
    const settled = await Promise.allSettled(readyWork);
    process.exitCode = settled.some(item => item.status === 'rejected') ? 1 : code;
  });
} else {
  const eligible = process.platform === 'linux' && process.env.UNBOUND_TEST_CODE_OWNER === '1';
  const native = { skip: !eligible, timeout: 30000 };

  test('fixed PDF validates original bytes and rejects every authority extension', () => {
    assert.equal(validFixedPdfInput(fixedInput()), true);
    for (const key of ['code', 'rpc', 'stdlib', 'xlsx', 'url', 'path', 'maxOutputBytes']) {
      assert.equal(validFixedPdfInput({ ...fixedInput(), [key]: 'forged' }), false);
    }
    assert.equal(validFixedPdfInput({ ...fixedInput(), bytes: 4 }), false);
    assert.equal(validFixedPdfInput({ ...fixedInput(), base64: 'AQID$' }), false);
    assert.equal(validFixedPdfInput({ ...fixedInput(), bytes: 25 * 1024 * 1024 + 1 }), false);
  });

  test('ordinary code cannot upgrade its launch to fixed PDF budgets', () => {
    const owner = fixtureOwner(() => {});
    owner.receipt = {}; owner.wrapper = { stdin: { write() {} } };
    assert.throws(() => owner.send(fixedInput()), /owner-invalid-execution/);
    assert.equal(owner.executionSent, false);
  });

  test('fixed launch refuses code or tool RPC and admits only exact outstanding ACK', () => {
    const written = [];
    const owner = fixtureOwner(() => {}, { fixedPdf: true });
    owner.receipt = {}; owner.wrapper = { stdin: { write(text) { written.push(text); } } };
    assert.throws(() => owner.send({ id: 1, code: 'return 1' }), /owner-invalid-execution/);
    owner.send(fixedInput());
    assert.throws(() => owner.send({ type: 'tool_rpc_result', id: 1, result: {} }), /owner-extra-execution/);
    assert.throws(() => owner.send({ type: 'pdf_ack', index: 0 }), /owner-extra-execution/);
    owner.pdfPendingAck = 0;
    assert.throws(() => owner.send({ type: 'pdf_ack', index: 1 }), /owner-extra-execution/);
    owner.send({ type: 'pdf_ack', index: 0 });
    assert.equal(owner.pdfPendingAck, null);
    assert.throws(() => owner.send({ type: 'pdf_ack', index: 0 }), /owner-extra-execution/);
    assert.equal(written.length, 2);
  });

  test('production owner bounds refuse invalid unit and lifetime before spawn', () => {
    assert.throws(() => fixtureOwner(() => {}, { nonce: 'foreign.service' }));
    assert.throws(() => fixtureOwner(() => {}, { lifetimeMs: 86400000 + 300000 + 60001 }));
  });

  test('actual kernel graph heartbeat and CPU freeze/resume with inherited descendant', native, async t => {
    const messages = [];
    const owner = fixtureOwner(value => messages.push(value));
    t.after(() => owner.close());
    await owner.start();
    await until(() => messages.filter(x => x.channel === 'sandbox').length >= 5);
    const receipt = owner.receipt;
    assert.equal(owner.kernel('memory.max'), String(2 * 1024 * 1024 * 1024));
    assert.equal(owner.kernel('memory.swap.max'), '0');
    assert.equal(owner.kernel('pids.max'), '128');
    assert.ok(owner.kernel('cgroup.procs').split('\n').length >= 2);
    owner.send({ id: 1, code: 'fixture' });
    await until(() => messages.some(x => x.channel === 'sandbox' && x.data.forged));
    assert.equal(messages.some(x => x.channel === 'owner' && x.event === 'retired'), false,
      'untrusted stdout must never become a control ACK');
    await owner.control(1, 'pause');
    assert.equal(owner.kernel('cgroup.freeze'), '1');
    const stat = owner.kernel('cpu.stat');
    await delay(160);
    assert.equal(owner.kernel('cpu.stat'), stat);
    await owner.control(2, 'resume');
    assert.equal(owner.kernel('cgroup.freeze'), '0');
    const count = messages.filter(x => x.channel === 'sandbox').length;
    await until(() => messages.filter(x => x.channel === 'sandbox').length > count + 3);
    await owner.close();
    const retired = messages.find(x => x.channel === 'owner' && x.event === 'retired');
    assert.ok(retired);
    assert.equal(retired.memoryEvents.oom, '0');
    assert.equal(retired.memoryEvents.oom_kill, '0');
    assert.ok(retired.births.length >= 2);
    assert.ok(retired.births.every(birth => !alive(birth)));
    await until(() => !existsSync(receipt.cgroup));
    console.log(JSON.stringify({ proof: 'kernel-graph-retired', receipt, ...retired }));
  });

  test('original removed kernel inode proves retirement but foreign proof and missing original FD refuse', native, async t => {
    const messages = [];
    let removedLink;
    const owner = fixtureOwner(value => {
      if (value.event === 'retired') removedLink = readlinkSync(`/proc/self/fd/${owner.fd}`);
      messages.push(value);
    }, { sandboxArgs: ['finite-child'] });
    t.after(() => owner.close());
    await owner.start();
    const original = owner.receipt;
    owner.receipt = { ...original, invocation: 'f'.repeat(32) };
    await assert.rejects(owner.verify({ allowRemoved: true }), /owner-proof-lost/);
    owner.receipt = { ...original, ino: String(BigInt(original.ino) + 1n) };
    await assert.rejects(owner.verify({ allowRemoved: true }), /owner-proof-lost/);
    owner.receipt = original;
    owner.send({ id: 1, code: 'fixture-exit' });
    await until(() => messages.some(value => value.event === 'retired'));
    await owner.close();
    assert.equal(removedLink, original.cgroup + ' (deleted)');
    assert.equal(existsSync(original.cgroup), false);
    const retired = messages.find(value => value.event === 'retired');
    assert.equal(retired.kernelRetirement.kind, 'kernelGroupRemoved');
    assert.equal(retired.kernelRetirement.dev, original.dev);
    assert.equal(retired.kernelRetirement.ino, original.ino);
    assert.equal(retired.kernelRetirement.invocation, original.invocation);
    assert.equal(retired.kernelRetirement.originalPathAbsent, true);
    assert.equal(retired.kernelRetirement.pinnedLinkDeleted, true);
    assert.equal(retired.retiredBirthCount, 1);
    assert.ok(retired.births.every(birth => !alive(birth)));
    assert.ok(retired.births.length <= 128);
    const repair = fixtureOwner(() => {}, { nonce: original.nonce });
    await assert.rejects(repair.adoptReceipt(original), { code: 'ENOENT' });
    assert.equal(repair.retired, false, 'without the original FD path absence cannot authorize retirement');
  });

  test('close joins actual pending launch before exact unit retirement', native, async t => {
    const spawned = deferred(), release = deferred(), messages = [];
    const owner = fixtureOwner(value => messages.push(value), {
      afterSpawn: async () => { spawned.resolve(); await release.promise; },
    });
    t.after(async () => { release.resolve(); await owner.close(); });
    const launch = owner.start();
    // Attach errors before any yield; the exact launch is still physically held.
    const joinedLaunch = launch.then(() => true, () => false);
    await spawned.promise;
    let closed = false;
    const closing = owner.close().then(() => { closed = true; });
    await delay(80);
    assert.equal(closed, false);
    assert.equal(messages.some(x => x.event === 'retired'), false);
    release.resolve();
    await joinedLaunch;
    await closing;
    assert.ok(owner.retired);
    assert.equal(messages.some(x => x.event === 'ready'), false, 'EOF closed admission before launch receipt');
    assert.ok(messages.find(x => x.event === 'retired').births.every(birth => !alive(birth)));
  });

  test('close joins held actual pause control then thaws and retires', native, async t => {
    const entered = deferred(), release = deferred();
    const owner = fixtureOwner(() => {}, {
      beforeControl: async action => { if (action === 'pause') { entered.resolve(); await release.promise; } },
    });
    t.after(async () => { release.resolve(); await owner.close(); });
    await owner.start();
    const pause = owner.control(1, 'pause');
    const joinedPause = pause.then(() => true, () => false);
    await entered.promise;
    let closed = false;
    const closing = owner.close().then(() => { closed = true; });
    await delay(80);
    assert.equal(closed, false);
    release.resolve();
    await joinedPause;
    await closing;
    assert.equal(owner.retired, true);
  });

  test('retiring one owned scope leaves independent live scope untouched', native, async t => {
    const first = fixtureOwner(() => {}), second = fixtureOwner(() => {});
    t.after(async () => {
      const errors = [];
      for (const owner of [first, second]) {
        try {
          await owner.close();
        } catch (error) {
          errors.push(error);
        }
      }
      if (errors.length === 1) throw errors[0];
      if (errors.length === 2) throw new AggregateError(errors, 'Both fixture owners failed to close');
    });
    await first.start(); await second.start();
    await first.close();
    assert.equal(second.retired, false);
    assert.match(second.kernel('cgroup.events'), /^populated 1$/m);
    assert.equal(processBirth(second.receipt.mainPid), second.receipt.mainBirth);
    await second.control(1, 'pause'); await second.control(2, 'resume');
    await second.close();
    assert.equal(second.retired, true);
  });

  test('actual app SIGKILL during held launch joins capture and retires exact native scope', native, async t => {
    const nonce=randomBytes(16).toString('hex');
    const parent=spawn(process.execPath,[SELF,'held-parent',nonce],
      {stdio:['ignore','pipe','pipe'],env:fixtureEnvironment()});
    const parentExit=new Promise(resolve=>parent.once('close',resolve));
    parent.stderr.resume();
    const held=deferred();
    const lines=createInterface({input:parent.stdout});
    lines.on('line',line=>{const value=JSON.parse(line);if(value.event==='held-launch')held.resolve(value);});
    const actual=await held.promise;
    const parentBirth=processBirth(parent.pid);
    t.after(async()=>{if(alive({pid:parent.pid,birth:parentBirth}))parent.kill('SIGKILL');await parentExit;});
    let info;
    const limit=performance.now()+10000;
    while(performance.now()<limit){
      const lookup=spawn('/usr/bin/systemctl',['--user','show',actual.unit,'-p','InvocationID','-p','MainPID','-p','ControlGroup','-p','Description'],
        {env:{PATH:'/usr/bin:/bin',LANG:'C.UTF-8',XDG_RUNTIME_DIR:`/run/user/${process.getuid()}`,
          DBUS_SESSION_BUS_ADDRESS:`unix:path=/run/user/${process.getuid()}/bus`},stdio:['ignore','pipe','ignore']});
      let output='';lookup.stdout.on('data',bytes=>{output+=bytes;});
      await new Promise(resolve=>lookup.once('close',resolve));
      info=Object.fromEntries(output.trim().split('\n').map(line=>{const split=line.indexOf('=');return[line.slice(0,split),line.slice(split+1)];}));
      if(info.InvocationID&&Number(info.MainPID)&&info.ControlGroup)break;
      await delay(10);
    }
    assert.ok(info?.InvocationID&&Number(info.MainPID)&&info.ControlGroup,'real launch exists while receipt capture remains held');
    assert.equal(info.Description,'UnboundChat code '+nonce);
    const cgroup='/sys/fs/cgroup'+info.ControlGroup;
    const mainBirth=processBirth(Number(info.MainPID));
    assert.ok(alive({pid:actual.guardianPid,birth:actual.guardianBirth}));
    assert.ok(alive({pid:actual.wrapperPid,birth:actual.wrapperBirth}));
    parent.kill('SIGKILL');await parentExit;
    await until(()=>!alive({pid:actual.guardianPid,birth:actual.guardianBirth}));
    await until(()=>!existsSync(cgroup));
    assert.equal(alive({pid:actual.wrapperPid,birth:actual.wrapperBirth}),false);
    assert.equal(alive({pid:Number(info.MainPID),birth:mainBirth}),false);
    console.log(JSON.stringify({proof:'actual-parent-sigkill-held-launch-retired',actual,invocation:info.InvocationID,cgroup}));
  });

  test('actual app SIGKILL makes surviving guardian retire sibling scope despite EPIPE', native, async t => {
    const nonce = randomBytes(16).toString('hex');
    const parent = spawn(process.execPath, [SELF, 'parent', nonce, process.env.UNBOUND_TEST_CHROMIUM],
      { stdio: ['ignore', 'pipe', 'pipe'], env: fixtureEnvironment() });
    const parentExit = new Promise(resolve => parent.once('close', resolve));
    parent.stderr.resume();
    const ready = deferred();
    const lines = createInterface({ input: parent.stdout });
    lines.on('line', line => ready.resolve(JSON.parse(line).receipt));
    const receipt = await ready.promise;
    t.after(async () => {
      if (alive({ pid: parent.pid, birth: parentBirth })) parent.kill('SIGKILL');
      await parentExit;
      if (existsSync(receipt.cgroup)) {
        const repair = fixtureOwner(() => {}, { nonce });
        await repair.adoptReceipt(receipt); await repair.close();
      }
    });
    const parentBirth = processBirth(parent.pid);
    await until(() => readFileSync(`${receipt.cgroup}/cgroup.procs`, 'utf8').trim().split('\n').length > 2);
    const nativeBirths = readFileSync(`${receipt.cgroup}/cgroup.procs`, 'utf8').trim().split('\n')
      .map(pid => ({pid:Number(pid),birth:processBirth(Number(pid))}));
    parent.kill('SIGKILL');
    await parentExit;
    await until(() => !alive({ pid: receipt.guardianPid, birth: receipt.guardianBirth }));
    await until(() => !existsSync(receipt.cgroup));
    assert.equal(alive({ pid: receipt.mainPid, birth: receipt.mainBirth }), false);
    assert.ok(nativeBirths.every(birth => !alive(birth)));
    console.log(JSON.stringify({ proof: 'actual-parent-sigkill-retired', receipt, nativeBirths }));
  });
}
