// SPDX-License-Identifier: MIT
// Evaluation transport only. The executed body/HTML are injected unchanged
// from WebViewCodeSandbox; this is not an Android WebView implementation.
import {lstatSync, mkdtempSync, readdirSync, readFileSync, renameSync, rmSync, statSync,
  writeFileSync} from 'node:fs';
import {join} from 'node:path';
import {createInterface} from 'node:readline';
import {readFile} from 'node:fs/promises';
import {processBirth} from '../../../linux/browser/code_process_owner.mjs';

// Each run keeps Playwright's profile and Chromium's temp files in its own
// /tmp/ubc-rnd-<pidns>.<pid>.<starttime>.XXXXXX dir (base36), the same rules
// as linux/browser/sandbox.mjs with its own prefix. The owner starts this
// driver with `env -i ... TMPDIR=/tmp`, so any TMPDIR a caller passed is gone;
// the driver must set its own. The base is a short /tmp path because Chromium
// adds a singleton socket under TMPDIR and Unix socket paths are capped at
// 108 bytes. A SIGKILLed run's dir is swept by a later start.
const RUN_TEMP_BASE = '/tmp';
const RUN_TEMP_PREFIX = 'ubc-rnd-';
const RUN_TEMP_NAME = /^ubc-rnd-([0-9a-z]{1,13})\.([0-9a-z]{1,13})\.([0-9a-z]{1,13})\.[0-9A-Za-z]{6}$/;
const BOOT_FILE = 'boot_id';
const BOOT_ID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const SWEEP_REMOVAL_LIMIT = 64;

function runIdentity() {
  const birth = processBirth(process.pid);
  const boot = readFileSync('/proc/sys/kernel/random/boot_id', 'utf8').trim();
  if (!/^\d+$/.test(birth) || !BOOT_ID.test(boot)) throw new Error('run_identity_unreadable');
  return {pidns: statSync('/proc/self/ns/pid').ino, pid: process.pid, birth, boot};
}

// Unknown read errors count as alive: the sweep only removes what it can
// prove dead.
function processAlive(pid, birth) {
  try { return processBirth(pid) === birth; } catch (error) { return error.code !== 'ENOENT'; }
}

function deadRunDir(path, name, identity) {
  const match = RUN_TEMP_NAME.exec(name);
  if (!match) return false;
  let stat;
  try { stat = lstatSync(path); } catch { return false; }
  if (!stat.isDirectory() || stat.uid !== process.getuid() || (stat.mode & 0o7777) !== 0o700) return false;
  if (parseInt(match[1], 36) !== identity.pidns) return false;
  let boot;
  try { boot = readFileSync(join(path, BOOT_FILE), 'utf8').trim(); } catch { return false; }
  // No boot file yet: the owner may still be starting. Skip it.
  if (!BOOT_ID.test(boot)) return false;
  // A dir from another boot is dead; start times restart at each boot.
  if (boot !== identity.boot) return true;
  const pid = parseInt(match[2], 36);
  return Number.isSafeInteger(pid) && pid > 0 && !processAlive(pid, String(parseInt(match[3], 36)));
}

// Removes dirs of runs that are proven dead. Two sweepers may race, so a
// vanished entry is fine. Bounded by removals, so skipped dirs can never
// block the sweep.
function sweepDeadRunDirs(identity) {
  let removed = 0;
  for (const name of readdirSync(RUN_TEMP_BASE)) {
    if (removed >= SWEEP_REMOVAL_LIMIT) break;
    if (!name.startsWith(RUN_TEMP_PREFIX)) continue;
    const path = join(RUN_TEMP_BASE, name);
    if (!deadRunDir(path, name, identity)) continue;
    // rm removes links inside the dir; it does not follow them.
    try { rmSync(path, {recursive: true, force: true}); removed++; } catch { /* left for a later sweep */ }
  }
  return removed;
}

function createRunTempDir() {
  let identity;
  try { identity = runIdentity(); } catch {
    process.stderr.write('native_driver_tmp_fallback\n');
    return null;
  }
  try {
    const removed = sweepDeadRunDirs(identity);
    if (removed > 0) process.stderr.write(`native_driver_tmp_swept ${removed}\n`);
  } catch { process.stderr.write('native_driver_tmp_sweep_failed\n'); }
  let dir;
  try {
    // mkdtemp makes the dir with mode 0700 and its full name in one step.
    dir = mkdtempSync(join(RUN_TEMP_BASE, `${RUN_TEMP_PREFIX}${identity.pidns.toString(36)}.` +
      `${identity.pid.toString(36)}.${Number(identity.birth).toString(36)}.`));
    // A sweeper skips the dir until the boot file appears whole.
    writeFileSync(join(dir, `${BOOT_FILE}.new`), `${identity.boot}\n`, {mode: 0o600, flag: 'wx'});
    renameSync(join(dir, `${BOOT_FILE}.new`), join(dir, BOOT_FILE));
    return dir;
  } catch {
    if (dir) try { rmSync(dir, {recursive: true, force: true}); } catch { /* swept later */ }
    process.stderr.write('native_driver_tmp_fallback\n');
    return null;
  }
}

let runTempDir = null;
// The only cleanup. process.exit in the SIGTERM handler fires it too. A
// failure must not change the exit code; a dir left behind is swept later.
process.on('exit', () => {
  if (!runTempDir) return;
  try { rmSync(runTempDir, {recursive: true, force: true}); } catch { /* swept later */ }
});
runTempDir = createRunTempDir();
// Playwright puts its profile and artifacts under os.tmpdir(), which reads
// TMPDIR. If the dir could not be made, use /tmp as before.
process.env.TMPDIR = runTempDir ?? RUN_TEMP_BASE;

const config = JSON.parse(await readFile(process.argv[2], 'utf8'));
const {chromium} = await import(config.playwrightModule);
let browser;
process.on('SIGTERM', () => {
  if (!browser) process.exit(0);
  browser.close().finally(() => process.exit(0));
});
const pending = new Map();
let nextId = 0;
const rpc = (tool, args) => new Promise(resolve => {
  const id = ++nextId;
  pending.set(id, resolve);
  process.stdout.write(JSON.stringify({type:'tool_rpc', id, tool, args})+'\n');
});
createInterface({input:process.stdin}).on('line', async line => {
  const request = JSON.parse(line);
  if (request.type === 'tool_rpc_result') {
    const resolve = pending.get(request.id);
    if (resolve) { pending.delete(request.id); resolve(request.result); }
    return;
  }
  let phase = 'launch';
  try {
    // Chromium gets this run's TMPDIR too (see RUN_TEMP_BASE).
    browser = await chromium.launch({executablePath:request.chromium, chromiumSandbox:true, headless:true,
      env:{...process.env}});
    const context = await browser.newContext({offline:true, serviceWorkers:'block', acceptDownloads:false});
    await context.route('**/*', route => route.abort());
    const page = await context.newPage();
    phase = 'bootstrap';
    await page.exposeFunction('nativeRpc', rpc);
    await page.setContent(config.html);
    await page.evaluate(() => {
      window.flutter_inappwebview = {callHandler:(_handler, tool, args) => window.nativeRpc(tool, args)};
    });
    if (config.fault === 'renderer_crash') {
      phase = 'renderer_crash';
      // Actual Chromium renderer crash; distinct from Android callback fakes.
      const cdp = await context.newCDPSession(page);
      const never = new Promise(() => {});
      const crashed = new Promise(resolve => page.once('crash', () => resolve(true)));
      // A dying renderer may reject the command too. Only a page that still
      // answers proves that the crash was refused.
      const refused = cdp.send('Page.crash').then(() => never,
        () => page.evaluate(() => false).catch(() => never));
      if (!await Promise.race([crashed, refused])) throw new Error('crash refused');
      phase = 'renderer_crash_observed';
    }
    if (config.fault !== 'renderer_crash') phase = 'execution';
    const result = await page.evaluate(async ({body, request}) => {
      const AsyncFunction = Object.getPrototypeOf(async function(){}).constructor;
      return await new AsyncFunction('code','inputs','rpcEnabled','stdlibSource','pdfSource','pdfWorkerSource','xlsxSource',body)(
        request.code,request.inputs,request.rpc,request.stdlib,request.pdf,request.pdfWorker,request.xlsx);
    }, {body:config.body, request});
    process.stdout.write(JSON.stringify(result)+'\n');
  } catch (error) {
    const type = error?.constructor?.name;
    const causeType = ['Error','TimeoutError','TypeError'].includes(type) ? type : 'UnknownError';
    process.stdout.write(JSON.stringify({ok:false,result:null,console:[],output_files:[],elapsed_ms:0,timed_out:false,
      error:{name:'NativeEvaluationError',message:`Native evaluation failed at ${phase} (${causeType}).`}})+'\n');
  } finally {
    if (browser) await browser.close();
    browser = undefined;
  }
});
