import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { chmodSync, existsSync, lstatSync, readFileSync, rmSync, statSync,
  writeFileSync } from 'node:fs';
import { readFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { createInterface } from 'node:readline';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { processBirth } from '../code_process_owner.mjs';
import { browserIsAvailable, createBrowserFixtureDirectory, processDescendants,
  waitForProcessesGone, withDeadline } from './support.mjs';

const executable = process.env.UNBOUND_TEST_CHROMIUM;
const available = executable && await browserIsAvailable(executable);
if (executable) assert.ok(available, 'requested test Chromium must exist');
const nativeOptions = { timeout: 90_000, ...(available ? {} : { skip: 'test Chromium is not configured' }) };
const sandbox = fileURLToPath(new URL('../sandbox.mjs', import.meta.url));
const RUN_DIR = /^\/tmp\/ubc-sbx-[0-9a-z]+\.[0-9a-z]+\.[0-9a-z]+\.[0-9A-Za-z]{6}$/;
const ownPidns = statSync('/proc/self/ns/pid').ino;
const ownBoot = readFileSync('/proc/sys/kernel/random/boot_id', 'utf8').trim();

// One sandbox process with line-framed stdout and collected stderr.
function startSandbox() {
  const child = spawn(process.execPath, [sandbox], {
    env: { ...process.env, TMPDIR: '/tmp' }, stdio: ['pipe', 'pipe', 'pipe'],
  });
  const exited = once(child, 'exit');
  const replies = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  let stderr = '';
  child.stderr.setEncoding('utf8').on('data', chunk => { stderr += chunk; });
  return {
    child, exited,
    stderr: () => stderr,
    send: message => child.stdin.write(`${JSON.stringify(message)}\n`),
    next: async (ms = 40_000) => {
      const { value, done } = await withDeadline(replies.next(), ms);
      assert.equal(done, false, `sandbox closed stdout early: ${stderr}`);
      return JSON.parse(value);
    },
    async finish() {
      child.stdin.end();
      const [status] = await withDeadline(exited, 20_000);
      return status;
    },
    async kill() {
      if (child.exitCode !== null || child.signalCode !== null) return;
      const tree = [child.pid, ...await processDescendants(child.pid)];
      for (const pid of tree) { try { process.kill(pid, 'SIGKILL'); } catch { /* already gone */ } }
      await withDeadline(exited, 10_000);
      await waitForProcessesGone(tree, 10_000);
    },
  };
}

// The code waits on one tool call; the test answers it when it chooses.
const holdRequest = id => ({ id, code: 'await tools.hold({}); return 41;', inputs: [], chromium: executable, rpc: true });

// Chromium's main process carries --user-data-dir. Chromium rewrites its
// argv into one space-joined string, so match the flag instead of splitting
// on NUL.
async function chromiumProfile(rootPid) {
  for (const pid of await processDescendants(rootPid)) {
    let cmdline;
    try { cmdline = await readFile(`/proc/${pid}/cmdline`, 'utf8'); } catch { continue; }
    const profile = /(?:^|[\0 ])--user-data-dir=([^\0 ]+)/.exec(cmdline);
    if (profile) return profile[1];
  }
  assert.fail('no Chromium process with --user-data-dir');
}

// Waits for the held tool call, then returns the run's Chromium profile.
async function heldRunDir(run) {
  const rpc = await run.next();
  assert.equal(rpc.type, 'tool_rpc');
  assert.equal(rpc.tool, 'hold');
  return { rpc, profile: await chromiumProfile(run.child.pid) };
}

async function release(run, rpc, id) {
  run.send({ type: 'tool_rpc_result', id: rpc.id, result: { ok: true } });
  const reply = await run.next();
  assert.equal(reply.id, id);
  assert.equal(reply.ok, true, JSON.stringify(reply));
  assert.equal(reply.result, 41);
}

function suffix() {
  return randomUUID().replaceAll('-', '').slice(0, 6);
}
function runDirName({ pidns = ownPidns, pid, birth }) {
  return `ubc-sbx-${pidns.toString(36)}.${pid.toString(36)}.${Number(birth).toString(36)}.${suffix()}`;
}

// Sweep tests that must see one start's exact result run that start in a
// private mount namespace with a fresh tmpfs on /tmp, so no other start on
// this host can see, take or add a planted entry. `unshare -Urm` makes a user
// and a mount namespace only: the pid namespace, /proc and the boot id stay
// the host's, so the run-dir names, the liveness check and the boot check are
// the real ones. Our uid maps to root inside; the planted dirs and the sweeper
// share that uid, so the owner check compares like with like.
const PRIVATE_TMP_MOUNT = 'mount -t tmpfs -o mode=1777,size=16m tmpfs /tmp';
const privateTmp = spawnSync('unshare', ['-Urm', 'sh', '-c', PRIVATE_TMP_MOUNT],
  { encoding: 'utf8', timeout: 10_000 });
const privateTmpOptions = privateTmp.status === 0 ? {} : {
  skip: `needs a private /tmp (unshare -Urm + tmpfs mount): ${(privateTmp.error?.message ??
    privateTmp.stderr.trim()) || `exit ${privateTmp.status}`}`,
};

// Runs inside the namespace (stringified; no outer scope). Plants the plan in
// the private /tmp, runs one sandbox start to exit, and reports what is left.
function privateSweepChild() {
  const { spawnSync } = require('node:child_process');
  const fs = require('node:fs');
  const [planJson, sandbox] = process.argv.slice(-2);
  const plan = JSON.parse(planJson);
  const kind = path => {
    try {
      const stat = fs.lstatSync(path);
      return stat.isSymbolicLink() ? 'symlink' : stat.isDirectory() ? 'dir' : 'file';
    } catch { return 'missing'; }
  };
  const report = {
    tmpDev: fs.statSync('/tmp').dev,
    tmpBefore: fs.readdirSync('/tmp'),
    uid: process.getuid(),
    pidns: fs.statSync('/proc/self/ns/pid').ino,
    boot: fs.readFileSync('/proc/sys/kernel/random/boot_id', 'utf8').trim(),
  };
  fs.mkdirSync('/tmp/canary');
  fs.writeFileSync('/tmp/canary/keep', 'keep');
  for (const entry of plan) {
    const path = `/tmp/${entry.name}`;
    if (entry.kind === 'symlink') { fs.symlinkSync('/tmp/canary', path); continue; }
    if (entry.kind === 'file') { fs.writeFileSync(path, 'keep', { mode: 0o600 }); continue; }
    fs.mkdirSync(path, { mode: 0o700 });
    if (entry.boot !== null) fs.writeFileSync(`${path}/boot_id`, `${entry.boot}\n`, { mode: 0o600 });
    if (entry.linkInside) fs.symlinkSync('/tmp/canary', `${path}/link`);
    fs.chmodSync(path, entry.mode);
  }
  report.plantedUids = [...new Set(plan.map(entry => fs.lstatSync(`/tmp/${entry.name}`).uid))];
  const run = spawnSync(process.execPath, [sandbox], {
    input: '', encoding: 'utf8', timeout: 60_000, env: { ...process.env, TMPDIR: '/tmp' },
  });
  report.status = run.status;
  report.stderr = `${run.stderr}${run.error ? `\n${run.error.message}` : ''}`;
  report.after = plan.map(entry => kind(`/tmp/${entry.name}`));
  report.canary = fs.readFileSync('/tmp/canary/keep', 'utf8');
  const plannedNames = new Set(plan.map(entry => entry.name));
  report.strays = fs.readdirSync('/tmp').filter(name => name !== 'canary' && !plannedNames.has(name));
  process.stdout.write(JSON.stringify(report));
}

// plan: [{ name, kind: 'dir' | 'file' | 'symlink', mode, boot, linkInside }].
// Returns the start's swept count and each entry's kind after the start.
function sweepInPrivateTmp(plan) {
  const entries = plan.map(entry => ({ kind: 'dir', mode: 0o700, boot: ownBoot, linkInside: false, ...entry }));
  const result = spawnSync('unshare', ['-Urm', 'sh', '-c', `${PRIVATE_TMP_MOUNT} && exec "$@"`, 'sh',
    process.execPath, '-e', `(${privateSweepChild})()`, JSON.stringify(entries), sandbox],
  { encoding: 'utf8', timeout: 80_000 });
  assert.equal(result.status, 0, `private /tmp run failed: ${result.error?.message ?? result.stderr}`);
  const report = JSON.parse(result.stdout);
  // The sweep rules really apply inside: a fresh /tmp of its own, our pid
  // namespace and boot id, and planted entries owned by the sweeper's uid.
  assert.notEqual(report.tmpDev, statSync('/tmp').dev, 'the namespace has its own /tmp');
  assert.deepEqual(report.tmpBefore, [], 'the private /tmp starts empty');
  assert.equal(report.pidns, ownPidns, 'same pid namespace inside');
  assert.equal(report.boot, ownBoot, 'same boot id inside');
  assert.deepEqual(report.plantedUids, [report.uid], 'planted entries are owned by the sweeper uid');
  assert.equal(report.status, 0, report.stderr);
  assert.equal(report.canary, 'keep', 'canary untouched');
  assert.deepEqual(report.strays, [], `the start removed its own run dir: ${report.stderr}`);
  const match = /^sandbox_tmp_swept (\d+)$/m.exec(report.stderr);
  return {
    swept: match ? Number(match[1]) : 0,
    stderr: report.stderr,
    after: Object.fromEntries(entries.map((entry, i) => [entry.name, report.after[i]])),
  };
}

// The owner has full rights on a shielded (0701) dir, so no mode reset is needed.
function removeAll(paths) {
  for (const path of paths) rmSync(path, { recursive: true, force: true });
}

// Every sandbox start on this host sweeps /tmp (sandbox.mjs RUN_TEMP_BASE),
// including starts from other test runs. A sweep never takes a dir whose mode
// is not 0700, so a test shields a run dir it must observe with 0701; the
// owner keeps full rights, so the run's own exit handler can still remove it.
function shieldFromSweeps(dir) {
  chmodSync(dir, 0o701);
}
function unshield(dir) {
  chmodSync(dir, 0o700);
}
// No pid namespace inode is this large (proc inode numbers are 32-bit), so no
// sweeper on this host owns a dir named with it.
const unrealPidns = 2 ** 40 + ownPidns;

// The pid and start time of a process that has already exited.
async function deadIdentity() {
  const child = spawn(process.execPath, ['-e', 'setTimeout(() => {}, 60000)'], { stdio: 'ignore' });
  await once(child, 'spawn');
  const identity = { pid: child.pid, birth: processBirth(child.pid) };
  const exited = once(child, 'exit');
  child.kill('SIGKILL');
  await exited;
  await waitForProcessesGone([child.pid]);
  return identity;
}

async function startAndExit() {
  const run = startSandbox();
  assert.equal(await run.finish(), 0, run.stderr());
  return run.stderr();
}

// Chromium reuses its environ memory for its process title, so
// /proc/<pid>/environ cannot show its TMPDIR. A wrapper records the TMPDIR
// Chromium is started with, then runs the real Chromium.
async function chromiumSpy() {
  const directory = await createBrowserFixtureDirectory('ubc-sbx-spy-');
  const record = join(directory, 'tmpdir');
  const wrapper = join(directory, 'chromium');
  for (const path of [record, executable]) assert.doesNotMatch(path, /['\\\n]/);
  writeFileSync(wrapper, `#!/bin/sh\nprintf '%s' "$TMPDIR" > '${record}'\nexec '${executable}' "$@"\n`, { mode: 0o700 });
  return { directory, record, wrapper };
}

test('a run puts Playwright and Chromium temp files in its own dir and removes it on exit', nativeOptions, async () => {
  const spy = await chromiumSpy();
  const run = startSandbox();
  let dir;
  try {
    run.send({ ...holdRequest(1), chromium: spy.wrapper });
    const { rpc, profile } = await heldRunDir(run);
    dir = dirname(profile);
    assert.match(dir, RUN_DIR, `Playwright profile ${profile} is not under a per-run dir`);
    assert.equal(readFileSync(spy.record, 'utf8'), dir, 'Chromium TMPDIR is the per-run dir');
    assert.ok(Buffer.byteLength(dir) <= 48, `per-run dir ${dir} stays short`);
    assert.equal(lstatSync(dir).mode & 0o7777, 0o700);
    assert.equal(readFileSync(join(dir, 'boot_id'), 'utf8').trim(), ownBoot);
    // Only this run's exit handler can now remove the dir.
    shieldFromSweeps(dir);
    await release(run, rpc, 1);
    assert.equal(await run.finish(), 0, run.stderr());
    assert.equal(existsSync(dir), false, 'the exit handler removed the per-run dir');
  } finally {
    // A failed run can leave the shielded dir, which no sweep will take.
    try { await run.kill(); } finally {
      if (dir) removeAll([dir]);
      rmSync(spy.directory, { recursive: true, force: true });
    }
  }
});

test('a killed run leaves its dir, and the next run sweeps it', nativeOptions, async () => {
  const first = startSandbox();
  let dir;
  try {
    first.send(holdRequest(1));
    dir = dirname((await heldRunDir(first)).profile);
    assert.match(dir, RUN_DIR);
    // The exit handler would still remove a shielded dir; no sweep can.
    shieldFromSweeps(dir);
    await first.kill();
    assert.equal(existsSync(dir), true, 'SIGKILL skips the exit handler');
    unshield(dir);
    // From here any start on this host may sweep it first. Every start uses
    // the same rule, so the dir being gone proves a killed run's real dir
    // counts as dead.
    await startAndExit();
    assert.equal(existsSync(dir), false, 'a start swept the dead run dir');
  } finally {
    try { await first.kill(); } finally { if (dir) removeAll([dir]); }
  }
});

test('a start does not sweep the dir of a live sibling run', nativeOptions, async () => {
  // A live run's dir is out of every sweep's reach by the rule under test, so
  // no other start on this host may remove it either.
  const a = startSandbox();
  let b;
  try {
    a.send(holdRequest(1));
    const held = await heldRunDir(a);
    const dir = dirname(held.profile);
    assert.match(dir, RUN_DIR);
    // B starts, and sweeps, only once A's dir and boot file exist.
    b = startSandbox();
    b.send({ id: 2, code: 'return 2;', inputs: [], chromium: executable });
    const reply = await b.next();
    assert.equal(reply.ok, true, JSON.stringify(reply));
    assert.equal(reply.result, 2);
    assert.equal(await b.finish(), 0, b.stderr());
    assert.equal(existsSync(dir), true, 'the live run A keeps its dir');
    assert.equal(existsSync(held.profile), true, 'the live run A keeps its profile');
    await release(a, held.rpc, 1);
    assert.equal(await a.finish(), 0, a.stderr());
  } finally {
    await a.kill();
    await b?.kill();
  }
});

test('the sweep removes only dead, owned, well-formed run dirs', privateTmpOptions, async () => {
  // Runs in a private /tmp: only our start can remove a planted entry.
  const dead = await deadIdentity();
  const live = { pid: process.pid, birth: processBirth(process.pid) };
  const kept = {
    symlink: { name: runDirName(dead), kind: 'symlink' },
    plainFile: { name: runDirName(dead), kind: 'file' },
    openMode: { name: runDirName(dead), mode: 0o755 },
    live: { name: runDirName(live) },
    foreignPidns: { name: runDirName({ ...dead, pidns: unrealPidns }) },
    noBootFile: { name: runDirName(dead), boot: null },
  };
  const removed = {
    // A link inside a dead dir is removed, never followed (the canary stays).
    dead: { name: runDirName(dead), linkInside: true },
    // An older boot is dead even when its pid and start time match a live process.
    otherBoot: { name: runDirName(live), boot: randomUUID() },
  };
  const { swept, stderr, after } = sweepInPrivateTmp([...Object.values(kept), ...Object.values(removed)]);
  for (const [label, entry] of Object.entries(kept)) {
    assert.equal(after[entry.name], entry.kind ?? 'dir', `${label} kept`);
  }
  for (const [label, entry] of Object.entries(removed)) {
    assert.equal(after[entry.name], 'missing', `${label} dir removed`);
  }
  assert.equal(swept, 2, `the start removed exactly the two dead dirs: ${stderr}`);
});

test('one start removes at most 64 dead run dirs', privateTmpOptions, async () => {
  // Runs in a private /tmp: no other start can take a planted dir, so the
  // count and the dirs left are this start's alone.
  const dead = await deadIdentity();
  const plan = Array.from({ length: 70 }, () => ({ name: runDirName(dead) }));
  const { swept, stderr, after } = sweepInPrivateTmp(plan);
  assert.equal(swept, 64, `one start removed ${swept}: ${stderr}`);
  const left = Object.values(after).filter(kind => kind === 'dir').length;
  assert.equal(left, 70 - 64, 'the cap stopped the sweep with dead dirs left');
});
