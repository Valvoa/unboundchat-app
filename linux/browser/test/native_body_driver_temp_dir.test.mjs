import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { existsSync, lstatSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { readFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { createInterface } from 'node:readline';
import { after, test } from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { processBirth } from '../code_process_owner.mjs';
import { browserIsAvailable, createBrowserFixtureDirectory, processDescendants,
  waitForProcessesGone, withDeadline } from './support.mjs';

// The research-native test driver (test/helpers/research_native/) runs under
// the code owner with TMPDIR=/tmp. It must keep Playwright's and Chromium's
// temp files in its own /tmp/ubc-rnd-* dir, so a killed run leaves nothing a
// later start cannot prove dead and sweep. Same rules as sandbox_temp_dir.test.mjs.
const executable = process.env.UNBOUND_TEST_CHROMIUM;
const available = executable && await browserIsAvailable(executable);
if (executable) assert.ok(available, 'requested test Chromium must exist');
const nativeOptions = { timeout: 90_000, ...(available ? {} : { skip: 'test Chromium is not configured' }) };
const repoRoot = fileURLToPath(new URL('../../../', import.meta.url));
const driver = join(repoRoot, 'test/helpers/research_native/native_body_driver.mjs');
const playwright = process.env.UNBOUND_RESEARCH_TEST_PLAYWRIGHT ??
  join(repoRoot, 'linux/browser/node_modules/playwright-core');
const RUN_DIR = /^\/tmp\/ubc-rnd-[0-9a-z]+\.[0-9a-z]+\.[0-9a-z]+\.[0-9A-Za-z]{6}$/;
const ownPidns = statSync('/proc/self/ns/pid').ino;
const ownBoot = readFileSync('/proc/sys/kernel/random/boot_id', 'utf8').trim();

// The driver's config: a body that waits on one tool call the test never
// answers, so the run holds its browser open.
const fixtureDir = await createBrowserFixtureDirectory('ubc-rnd-test-');
after(() => rmSync(fixtureDir, { recursive: true, force: true }));
const configPath = join(fixtureDir, 'native.json');
writeFileSync(configPath, JSON.stringify({
  body: "return await window.flutter_inappwebview.callHandler('ub', 'hold', {});",
  html: '<!doctype html><title>native body driver temp dir</title>',
  playwrightModule: pathToFileURL(join(playwright, 'index.mjs')).href,
  fault: null,
}));

// One driver started directly, as the owner does: TMPDIR=/tmp.
function startDriver() {
  const child = spawn(process.execPath, [driver, configPath], {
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
      assert.equal(done, false, `driver closed stdout early: ${stderr}`);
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

// Chromium's main process carries --user-data-dir. Chromium rewrites its
// argv into one space-joined string, so match the flag instead of splitting.
async function chromiumProfile(rootPid) {
  for (const pid of await processDescendants(rootPid)) {
    let cmdline;
    try { cmdline = await readFile(`/proc/${pid}/cmdline`, 'utf8'); } catch { continue; }
    const profile = /(?:^|[\0 ])--user-data-dir=([^\0 ]+)/.exec(cmdline);
    if (profile) return profile[1];
  }
  assert.fail('no Chromium process with --user-data-dir');
}

// Chromium reuses its environ memory for its process title, so a wrapper
// records the TMPDIR Chromium is started with, then runs the real Chromium.
async function chromiumSpy() {
  const directory = await createBrowserFixtureDirectory('ubc-rnd-spy-');
  const record = join(directory, 'tmpdir');
  const wrapper = join(directory, 'chromium');
  for (const path of [record, executable]) assert.doesNotMatch(path, /['\\\n]/);
  writeFileSync(wrapper, `#!/bin/sh\nprintf '%s' "$TMPDIR" > '${record}'\nexec '${executable}' "$@"\n`, { mode: 0o700 });
  return { directory, record, wrapper };
}

// Sends the request, waits for the held tool call, returns the run's dir.
async function heldRunDir(run, chromium = executable) {
  run.send({ type: 'execute', chromium, code: '', inputs: [], rpc: true });
  const rpc = await run.next();
  assert.equal(rpc.type, 'tool_rpc', JSON.stringify(rpc));
  assert.equal(rpc.tool, 'hold');
  const profile = await chromiumProfile(run.child.pid);
  return { profile, dir: dirname(profile) };
}

test('a killed driver run kept its temp files in its own dir, and the next start sweeps it', nativeOptions, async () => {
  const spy = await chromiumSpy();
  const first = startDriver();
  let dir, second;
  try {
    ({ dir } = await heldRunDir(first, spy.wrapper));
    // Without its own dir the profile sits straight in /tmp.
    assert.match(dir, RUN_DIR, `Playwright profile is not under a per-run dir: ${dir}`);
    assert.equal(readFileSync(spy.record, 'utf8'), dir, 'Chromium TMPDIR is the per-run dir');
    assert.ok(Buffer.byteLength(dir) <= 48, `per-run dir ${dir} stays short`);
    assert.equal(lstatSync(dir).mode & 0o7777, 0o700);
    assert.equal(readFileSync(join(dir, 'boot_id'), 'utf8').trim(), ownBoot);
    // SIGKILL: no exit handler, no Playwright cleanup, as in a unit kill.
    await first.kill();
    // From here any start on this host may sweep it first; every start uses
    // the same rule, so the dir being gone proves it counts as dead.
    second = startDriver();
    assert.equal(await second.finish(), 0, second.stderr());
    assert.equal(existsSync(dir), false, `a start swept the killed run's dir: ${second.stderr()}`);
  } finally {
    // A failing run must not leave its dir or a second driver behind. Remove the dir only when it
    // is a per-run dir: on the old driver `dir` is plain /tmp.
    try { await first.kill(); await second?.kill(); } finally {
      if (dir && RUN_DIR.test(dir)) rmSync(dir, { recursive: true, force: true });
      rmSync(spy.directory, { recursive: true, force: true });
    }
  }
});

test('a driver start does not sweep the dir of a live run', nativeOptions, async () => {
  const a = startDriver();
  let b;
  try {
    const held = await heldRunDir(a);
    assert.match(held.dir, RUN_DIR);
    b = startDriver();
    assert.equal(await b.finish(), 0, b.stderr());
    assert.equal(existsSync(held.profile), true, 'the live run keeps its dir and profile');
    // A clean exit removes the dir in the exit handler.
    a.child.kill('SIGTERM');
    await withDeadline(a.exited, 20_000);
    assert.equal(existsSync(held.dir), false, 'the exit handler removed the run dir');
  } finally {
    await a.kill();
    await b?.kill();
  }
});

// The sweep rules, in a private /tmp: `unshare -Urm` makes a user and mount
// namespace with a fresh tmpfs on /tmp; the pid namespace, /proc and boot id
// stay the host's, so the checks are the real ones and no other start can
// take or add an entry.
const PRIVATE_TMP_MOUNT = 'mount -t tmpfs -o mode=1777,size=16m tmpfs /tmp';
const privateTmp = spawnSync('unshare', ['-Urm', 'sh', '-c', PRIVATE_TMP_MOUNT],
  { encoding: 'utf8', timeout: 10_000 });
const privateTmpOptions = privateTmp.status === 0 ? {} : {
  skip: `needs a private /tmp (unshare -Urm + tmpfs mount): ${(privateTmp.error?.message ??
    privateTmp.stderr.trim()) || `exit ${privateTmp.status}`}`,
};

// Runs inside the namespace (stringified; no outer scope).
function privateSweepChild() {
  const { spawnSync } = require('node:child_process');
  const fs = require('node:fs');
  const [planJson, driver, config] = process.argv.slice(-3);
  const plan = JSON.parse(planJson);
  const kind = path => {
    try {
      const stat = fs.lstatSync(path);
      return stat.isSymbolicLink() ? 'symlink' : stat.isDirectory() ? 'dir' : 'file';
    } catch { return 'missing'; }
  };
  const report = { tmpBefore: fs.readdirSync('/tmp'), uid: process.getuid() };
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
  const run = spawnSync(process.execPath, [driver, config], {
    input: '', encoding: 'utf8', timeout: 60_000, env: { ...process.env, TMPDIR: '/tmp' },
  });
  report.status = run.status;
  report.stderr = `${run.stderr}${run.error ? `\n${run.error.message}` : ''}`;
  report.after = plan.map(entry => kind(`/tmp/${entry.name}`));
  report.canary = fs.readFileSync('/tmp/canary/keep', 'utf8');
  const planned = new Set(plan.map(entry => entry.name));
  report.strays = fs.readdirSync('/tmp').filter(name => name !== 'canary' && !planned.has(name));
  process.stdout.write(JSON.stringify(report));
}

function sweepInPrivateTmp(plan) {
  assert.equal(new Set(plan.map(entry => entry.name)).size, plan.length, 'planted names must be unique');
  const entries = plan.map(entry => ({ kind: 'dir', mode: 0o700, boot: ownBoot, linkInside: false, ...entry }));
  const result = spawnSync('unshare', ['-Urm', 'sh', '-c', `${PRIVATE_TMP_MOUNT} && exec "$@"`, 'sh',
    process.execPath, '-e', `(${privateSweepChild})()`, JSON.stringify(entries), driver, configPath],
  { encoding: 'utf8', timeout: 80_000 });
  assert.equal(result.status, 0, `private /tmp run failed: ${result.error?.message ?? result.stderr}`);
  const report = JSON.parse(result.stdout);
  assert.deepEqual(report.tmpBefore, [], 'the private /tmp starts empty');
  assert.deepEqual(report.plantedUids, [report.uid], 'planted entries are owned by the sweeper uid');
  assert.equal(report.status, 0, report.stderr);
  assert.equal(report.canary, 'keep', 'canary untouched');
  assert.deepEqual(report.strays, [], `the start removed its own run dir: ${report.stderr}`);
  const match = /^native_driver_tmp_swept (\d+)$/m.exec(report.stderr);
  return {
    swept: match ? Number(match[1]) : 0,
    stderr: report.stderr,
    after: Object.fromEntries(entries.map((entry, i) => [entry.name, report.after[i]])),
  };
}

let nextRunDirSuffix = 0;
function runDirName({ pidns = ownPidns, pid, birth }) {
  assert.ok(nextRunDirSuffix < 36 ** 6, 'run-dir suffixes exhausted');
  const suffix = (nextRunDirSuffix++).toString(36).padStart(6, '0');
  return `ubc-rnd-${pidns.toString(36)}.${pid.toString(36)}.${Number(birth).toString(36)}.${suffix}`;
}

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

test('the driver sweep removes only dead, owned, well-formed run dirs, at most 64', privateTmpOptions, async () => {
  const dead = await deadIdentity();
  const live = { pid: process.pid, birth: processBirth(process.pid) };
  const kept = {
    symlink: { name: runDirName(dead), kind: 'symlink' },
    plainFile: { name: runDirName(dead), kind: 'file' },
    openMode: { name: runDirName(dead), mode: 0o755 },
    live: { name: runDirName(live) },
    foreignPidns: { name: runDirName({ ...dead, pidns: 2 ** 40 + ownPidns }) },
    noBootFile: { name: runDirName(dead), boot: null },
    sandboxPrefix: { name: runDirName(dead).replace('ubc-rnd-', 'ubc-sbx-') },
  };
  const removed = {
    dead: { name: runDirName(dead), linkInside: true },
    otherBoot: { name: runDirName(live), boot: randomUUID() },
  };
  const rules = sweepInPrivateTmp([...Object.values(kept), ...Object.values(removed)]);
  for (const [label, entry] of Object.entries(kept)) {
    assert.equal(rules.after[entry.name], entry.kind ?? 'dir', `${label} kept`);
  }
  for (const [label, entry] of Object.entries(removed)) {
    assert.equal(rules.after[entry.name], 'missing', `${label} removed`);
  }
  assert.equal(rules.swept, 2, rules.stderr);

  const cap = sweepInPrivateTmp(Array.from({ length: 70 }, () => ({ name: runDirName(dead) })));
  assert.equal(cap.swept, 64, cap.stderr);
  assert.equal(Object.values(cap.after).filter(kind => kind === 'dir').length, 6);
});
