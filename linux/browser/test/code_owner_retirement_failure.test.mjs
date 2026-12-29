import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { existsSync, openSync, readFileSync, closeSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { createInterface } from 'node:readline';
import test from 'node:test';
// Qualification can exercise the installed guardian with the bundle's Node.
const { CodeProcessOwner, processBirth } = await import(
  process.env.UNBOUND_TEST_CODE_GUARDIAN || '../code_process_owner.mjs');

const SELF = fileURLToPath(import.meta.url);
const delay = ms => new Promise(resolve => setTimeout(resolve, ms));
async function waitUntil(check) {
  const until = performance.now() + 10000;
  while (!check()) {
    assert.ok(performance.now() < until, 'native phase must finish');
    await delay(10);
  }
}
function alive(pid, birth) {
  try { return processBirth(pid) === birth; }
  catch (error) {
    if (error.code === 'ENOENT' || error.code === 'ESRCH') return false;
    throw error;
  }
}
async function state(unit) {
  const child = spawn('/usr/bin/systemctl', ['--user', 'show', unit, '--property=ActiveState', '--value']);
  let text = '';
  child.stdout.on('data', bytes => { text += bytes; });
  child.stderr.resume();
  const code = await new Promise(resolve => child.once('close', resolve));
  assert.equal(code, 0);
  return text.trim();
}

if (process.argv[2] === 'finite-child') {
  createInterface({ input: process.stdin }).once('line', () => process.exit(0));
} else {
  test('retirement read error still stops the exact empty unit and joins its wrapper', {
    skip: process.platform !== 'linux' || process.env.UNBOUND_TEST_CODE_OWNER !== '1',
    timeout: 30000,
  }, async t => {
    const messages = [];
    const owner = new CodeProcessOwner({ nonce: randomBytes(16).toString('hex'),
      lifetimeMs: 40000, emit: message => messages.push(message),
      sandbox: SELF, sandboxArgs: ['finite-child'] });
    const originalProof = owner.retirementProof.bind(owner);
    t.after(async () => {
      owner.retirementProof = originalProof;
      // The red run must clean up too. Keep the original pinned descriptor.
      if (!owner.retired) await owner.retire();
    });
    await owner.start();
    clearInterval(owner.monitor);
    const receipt = owner.receipt;
    owner.send({ id: 1, code: 'controlled exit' });
    await waitUntil(() => !alive(receipt.mainPid, receipt.mainBirth) && !existsSync(receipt.cgroup));
    assert.equal(await state(owner.unit), 'active');
    const failure = new Error('controlled kernel read race');
    failure.code = 'ENOENT';
    owner.retirementProof = async () => {
      owner.retirementProof = originalProof;
      throw failure;
    };
    await assert.rejects(owner.close(), error => error === failure);
    assert.equal(await state(owner.unit), 'inactive',
      'an empty RemainAfterExit unit must be stopped even after a cleanup read error');
    assert.equal(alive(receipt.wrapperPid, receipt.wrapperBirth), false,
      'systemd-run must not keep the guardian alive after an unknown outcome');
    assert.equal(owner.retired, true, 'only the later actual kernel and birth proof confirms retirement');
    assert.equal(messages.some(message => message.event === 'retired'), true);
  });
  for (const readError of ['ENOENT', 'ENODEV']) {
    test(`group removed during a retirement read joins a fresh proof instead of failing close (${readError})`, {
      skip: process.platform !== 'linux' || process.env.UNBOUND_TEST_CODE_OWNER !== '1',
      timeout: 30000,
    }, async t => {
      const messages = [], phases = [];
      const owner = new CodeProcessOwner({ nonce: randomBytes(16).toString('hex'),
        lifetimeMs: 40000, emit: message => messages.push(message),
        sandbox: SELF, sandboxArgs: ['finite-child'] });
      const originalVerify = owner.verify.bind(owner);
      const originalKernel = owner.kernel.bind(owner);
      let counter;
      t.after(async () => {
        owner.verify = originalVerify;
        owner.kernel = originalKernel;
        if (counter !== undefined) closeSync(counter);
        if (!owner.retired) await owner.retire();
      });
      await owner.start();
      clearInterval(owner.monitor);
      const receipt = owner.receipt;
      let raced = false;
      owner.verify = async (options = {}) => {
        if (owner.closing && !raced) {
          raced = true;
          // Verify the live identity before releasing the fixture child. A
          // synthetic ENODEV with a still-live group accidentally tests thaw,
          // whose kernel acknowledgement depends on host scheduling.
          await originalVerify({ ...options, sample: false });
          owner.captureBirths();
          if (readError === 'ENODEV') {
            // kernfs distinguishes removal after open from removal before open.
            counter = openSync(`/proc/self/fd/${owner.fd}/memory.peak`, 'r');
            owner.kernel = name => name === 'memory.peak'
              ? readFileSync(counter, 'utf8').trim() : originalKernel(name);
          }
          phases.push('live');
          // Admission is already closed. This is the fixture's owned control
          // pipe, releasing its finite child at the precise sampling boundary.
          owner.wrapper.stdin.end('{"id":1,"code":"controlled exit"}\n');
          await waitUntil(() => !alive(receipt.mainPid, receipt.mainBirth) && !existsSync(receipt.cgroup));
          assert.equal(existsSync(receipt.cgroup), false,
            'the read error must describe a removed group, not a live child awaiting input');
          try { owner.sampleMemory(); }
          catch (error) {
            assert.equal(error.code, readError, 'the actual pinned kernfs read must fail');
            phases.push('removedRead');
            throw error;
          }
          assert.fail('a removed pinned group must not supply memory counters');
        }
        const info = await originalVerify(options);
        if (info.kernelGroupRemoved) phases.push('removedProof');
        return info;
      };
      await owner.close();
      assert.equal(raced, true);
      assert.deepEqual(phases.slice(0, 3), ['live', 'removedRead', 'removedProof']);
      assert.equal(owner.retired, true, 'the fresh proof retires the original owner');
      assert.equal(owner.births.size, 0);
      assert.equal(messages.find(message => message.event === 'retired').kernelRetirement.kind,
        'kernelGroupRemoved', 'only fresh kernel removal evidence grants retirement');
    });
  }
  test('lost invocation proof refuses unit stop but still joins its owned wrapper', {
    skip: process.platform !== 'linux' || process.env.UNBOUND_TEST_CODE_OWNER !== '1',
    timeout: 30000,
  }, async t => {
    const owner = new CodeProcessOwner({ nonce: randomBytes(16).toString('hex'),
      lifetimeMs: 40000, emit: () => {}, sandbox: SELF, sandboxArgs: ['finite-child'] });
    let original;
    t.after(async () => {
      if (original) owner.receipt = original;
      if (!owner.retired) await owner.retire();
    });
    await owner.start();
    clearInterval(owner.monitor);
    original = owner.receipt;
    owner.send({ id: 1, code: 'controlled exit' });
    await waitUntil(() => !alive(original.mainPid, original.mainBirth) && !existsSync(original.cgroup));
    owner.receipt = { ...original, invocation: 'f'.repeat(32) };
    await assert.rejects(owner.close(), /owner-proof-lost/);
    assert.equal(await state(owner.unit), 'active', 'an unproved invocation must not be stopped');
    assert.equal(owner.retired, false, 'missing identity remains unknown');
    assert.equal(alive(original.wrapperPid, original.wrapperBirth), false,
      'the separately owned wrapper can be joined without claiming unit retirement');
  });

  test('a second retirement proof error still stops the removed group and reaps the wrapper', {
    skip: process.platform !== 'linux' || process.env.UNBOUND_TEST_CODE_OWNER !== '1',
    timeout: 30000,
  }, async t => {
    const owner = new CodeProcessOwner({ nonce: randomBytes(16).toString('hex'),
      lifetimeMs: 40000, emit: () => {}, sandbox: SELF, sandboxArgs: ['finite-child'] });
    const originalProof = owner.retirementProof.bind(owner);
    t.after(async () => {
      owner.retirementProof = originalProof;
      if (!owner.retired) {
        // The red run owns the wrapper too. Stop only this exact fixture unit.
        const stop = spawn('/usr/bin/systemctl', ['--user', 'stop', owner.unit]);
        stop.stdout.resume(); stop.stderr.resume();
        await new Promise(resolve => stop.once('close', resolve));
        await owner.joinFailedWrapper();
      }
    });
    await owner.start();
    clearInterval(owner.monitor);
    const receipt = owner.receipt;
    owner.send({ id: 1, code: 'controlled exit' });
    await waitUntil(() => !alive(receipt.mainPid, receipt.mainBirth) && !existsSync(receipt.cgroup));
    const deadline = new Error('owner-retirement-deadline');
    deadline.code = 'ETIMEDOUT';
    owner.retirementProof = async () => { throw deadline; };
    await assert.rejects(owner.close(), error => error === deadline);
    assert.equal(await state(owner.unit), 'inactive',
      'repair must stop the exact unit even when its final proof also hits the deadline');
    assert.equal(alive(receipt.wrapperPid, receipt.wrapperBirth), false);
    assert.equal(owner.retired, false, 'a deadline remains UNKNOWN even after process cleanup');
  });

  test('unreadable resource counters cannot prevent stop after exact identity is proved', {
    skip: process.platform !== 'linux' || process.env.UNBOUND_TEST_CODE_OWNER !== '1',
    timeout: 30000,
  }, async t => {
    const owner = new CodeProcessOwner({nonce: randomBytes(16).toString('hex'),
      lifetimeMs: 40000, emit: () => {}, sandbox: SELF, sandboxArgs: ['finite-child']});
    const originalSample = owner.sampleMemory.bind(owner);
    t.after(async () => {
      owner.sampleMemory = originalSample;
      const stop = spawn('/usr/bin/systemctl', ['--user', 'stop', owner.unit]);
      stop.stdout.resume(); stop.stderr.resume();
      await new Promise(resolve => stop.once('close', resolve));
      await owner.joinFailedWrapper();
    });
    await owner.start();
    clearInterval(owner.monitor);
    const receipt = owner.receipt;
    const unavailable = new Error('controlled resource counter read failure');
    owner.sampleMemory = () => { throw unavailable; };
    await assert.rejects(owner.close(), error => error === unavailable);
    assert.equal(await state(owner.unit), 'inactive', 'resource telemetry is not unit identity');
    assert.equal(alive(receipt.wrapperPid, receipt.wrapperBirth), false);
    assert.equal(owner.retired, false, 'failed proof remains UNKNOWN');
  });

  test('a birth-join deadline repairs before stop even with an already removed cgroup', {
    skip: process.platform !== 'linux' || process.env.UNBOUND_TEST_CODE_OWNER !== '1',
    timeout: 30000,
  }, async t => {
    const owner = new CodeProcessOwner({nonce: randomBytes(16).toString('hex'),
      lifetimeMs: 40000, emit: () => {}, sandbox: SELF, sandboxArgs: ['finite-child']});
    const originalPrune = owner.pruneBirths.bind(owner);
    let closing, timer;
    t.after(async () => {
      clearTimeout(timer);
      owner.pruneBirths = originalPrune;
      if (closing) await Promise.allSettled([closing]);
      if (!owner.retired) await owner.retire();
    });
    await owner.start();
    clearInterval(owner.monitor);
    const receipt = owner.receipt;
    owner.send({id: 1, code: 'controlled exit'});
    await waitUntil(() => !alive(receipt.mainPid, receipt.mainBirth) && !existsSync(receipt.cgroup));
    assert.ok(owner.births.size > 0, 'the original main birth is still retained');
    // Hold birth observation until the wrapper is reaped. The old order waits
    // here forever because stop, which releases --wait, comes after this join.
    owner.pruneBirths = () => {
      if (!alive(receipt.wrapperPid, receipt.wrapperBirth)) originalPrune();
    };
    closing = owner.close();
    const result = await Promise.race([
      closing.then(() => ({ok: true}), error => ({error})),
      new Promise(resolve => { timer = setTimeout(() => resolve(null), 9000); }),
    ]);
    assert.equal(result?.error?.code, 'ETIMEDOUT',
      'retirement must leave the birth join and run repair before wrapper exit');
    assert.equal(owner.retired, true, 'only the later real kernel and birth proof clears debt');
    assert.equal(await state(owner.unit), 'inactive');
    assert.equal(alive(receipt.wrapperPid, receipt.wrapperBirth), false);
    await owner.close();
  });

  test('repair proves the original kernel group again after stopping a still-live unit', {
    skip: process.platform !== 'linux' || process.env.UNBOUND_TEST_CODE_OWNER !== '1',
    timeout: 30000,
  }, async t => {
    const messages = [];
    const owner = new CodeProcessOwner({nonce: randomBytes(16).toString('hex'),
      lifetimeMs: 40000, emit: value => messages.push(value), sandbox: SELF, sandboxArgs: ['finite-child']});
    t.after(async () => {
      const stop = spawn('/usr/bin/systemctl', ['--user', 'stop', owner.unit]);
      stop.stdout.resume(); stop.stderr.resume();
      await new Promise(resolve => stop.once('close', resolve));
      await owner.joinFailedWrapper();
      if (owner.fd !== null) { closeSync(owner.fd); owner.fd = null; }
    });
    await owner.start();
    clearInterval(owner.monitor);
    const original = owner.retirementProof.bind(owner);
    const deadline = new Error('owner-retirement-deadline'); deadline.code = 'ETIMEDOUT';
    owner.retirementProof = async options => {
      owner.retirementProof = original;
      throw deadline;
    };
    await assert.rejects(owner.close(), error => error === deadline,
      'the first deadline stays UNKNOWN even after actual repair proves retirement');
    assert.equal(owner.retired, true);
    const proof = messages.find(value => value.event === 'retired').kernelRetirement;
    assert.equal(proof.unitStopped, true, 'fresh pinned kernel evidence follows the actual stop');
    assert.ok(['populatedZero', 'stoppedKernelGroupRemoved'].includes(proof.kind));
    assert.equal(alive(owner.receipt.wrapperPid, owner.receipt.wrapperBirth), false);
    await owner.close();
  });

  test('wrapper exit between the birth check and signal is joined without an ESRCH failure', {
    skip: process.platform !== 'linux',
  }, async t => {
    const child = spawn(process.execPath, ['-e', 'setInterval(() => {}, 1000)'],
      {stdio: 'ignore'});
    const exited = new Promise(resolve => child.once('close', resolve));
    t.after(async () => { child.kill('SIGKILL'); await exited; });
    await new Promise((resolve, reject) => {
      child.once('spawn', resolve); child.once('error', reject);
    });
    const owner = new CodeProcessOwner({nonce: 'b'.repeat(32), lifetimeMs: 40000, emit: () => {}});
    owner.receipt = {wrapperPid: child.pid, wrapperBirth: processBirth(child.pid)};
    const originalKill = process.kill;
    process.kill = pid => {
      assert.equal(pid, child.pid, 'only the exact recorded wrapper may be signalled');
      const gone = new Error('controlled exit between birth read and signal');
      gone.code = 'ESRCH'; throw gone;
    };
    try {
      await owner.joinFailedWrapper();
      assert.equal(owner.retired, false, 'a signal result alone never proves retirement');
    } finally { process.kill = originalKill; }
  });

  test('a rejected close can be retried and concurrent callers share the same join', async () => {
    const owner = new CodeProcessOwner({nonce: 'a'.repeat(32), lifetimeMs: 40000, emit: () => {}});
    let attempts = 0;
    owner.retire = async () => {
      if (++attempts === 1) throw new Error('controlled retirement failure');
      owner.retired = true;
    };
    const first = owner.close();
    assert.equal(owner.close(), first);
    await assert.rejects(first, /controlled retirement failure/);
    await owner.close();
    assert.equal(attempts, 2, 'a failed close must not become the permanent cleanup result');
  });

}
