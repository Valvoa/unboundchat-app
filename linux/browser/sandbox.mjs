import { lstatSync, mkdtempSync, readdirSync, readFileSync, renameSync, rmSync, statSync,
  writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import { chromium } from 'playwright-core';
import { processBirth } from './code_process_owner.mjs';

// Each run keeps Playwright's profile and Chromium's temp files in its own
// /tmp/ubc-sbx-<pidns>.<pid>.<starttime>.XXXXXX dir (base36). The name says
// which process owns the dir, so a later start can tell a killed run's dir
// from a live one. The base is always /tmp, not the inherited TMPDIR:
// Chromium adds a singleton socket path under TMPDIR, and the Linux Unix
// socket path limit applies even when a long inherited dir is valid.
const RUN_TEMP_BASE = '/tmp';
const RUN_TEMP_PREFIX = 'ubc-sbx-';
const RUN_TEMP_NAME = /^ubc-sbx-([0-9a-z]{1,13})\.([0-9a-z]{1,13})\.([0-9a-z]{1,13})\.[0-9A-Za-z]{6}$/;
const BOOT_FILE = 'boot_id';
const BOOT_ID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const SWEEP_REMOVAL_LIMIT = 64;

function runIdentity() {
  const birth = processBirth(process.pid);
  const boot = readFileSync('/proc/sys/kernel/random/boot_id', 'utf8').trim();
  if (!/^\d+$/.test(birth) || !BOOT_ID.test(boot)) throw new Error('run_identity_unreadable');
  return { pidns: statSync('/proc/self/ns/pid').ino, pid: process.pid, birth, boot };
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
// vanished entry is fine. Bounded by removals, so dirs that are skipped
// (other users, other pid namespaces) can never block the sweep.
function sweepDeadRunDirs(identity) {
  let removed = 0;
  for (const name of readdirSync(RUN_TEMP_BASE)) {
    if (removed >= SWEEP_REMOVAL_LIMIT) break;
    if (!name.startsWith(RUN_TEMP_PREFIX)) continue;
    const path = join(RUN_TEMP_BASE, name);
    if (!deadRunDir(path, name, identity)) continue;
    // rm removes links inside the dir; it does not follow them.
    try { rmSync(path, { recursive: true, force: true }); removed++; } catch { /* left for a later sweep */ }
  }
  return removed;
}

function createRunTempDir() {
  let identity;
  try { identity = runIdentity(); } catch {
    process.stderr.write('sandbox_tmp_fallback\n');
    return null;
  }
  try {
    const removed = sweepDeadRunDirs(identity);
    if (removed > 0) process.stderr.write(`sandbox_tmp_swept ${removed}\n`);
  } catch { process.stderr.write('sandbox_tmp_sweep_failed\n'); }
  let dir;
  try {
    // mkdtemp makes the dir with mode 0700 and its full name in one step.
    dir = mkdtempSync(join(RUN_TEMP_BASE, `${RUN_TEMP_PREFIX}${identity.pidns.toString(36)}.` +
      `${identity.pid.toString(36)}.${Number(identity.birth).toString(36)}.`));
    // A sweeper skips the dir until the boot file appears whole.
    writeFileSync(join(dir, `${BOOT_FILE}.new`), `${identity.boot}\n`, { mode: 0o600, flag: 'wx' });
    renameSync(join(dir, `${BOOT_FILE}.new`), join(dir, BOOT_FILE));
    return dir;
  } catch {
    if (dir) try { rmSync(dir, { recursive: true, force: true }); } catch { /* swept later */ }
    process.stderr.write('sandbox_tmp_fallback\n');
    return null;
  }
}

let runTempDir = null;
// The only cleanup. process.exit in the SIGTERM handler fires it too. A
// failure must not change the exit code; a dir left behind is swept later.
process.on('exit', () => {
  if (!runTempDir) return;
  try { rmSync(runTempDir, { recursive: true, force: true }); } catch { /* swept later */ }
});
runTempDir = createRunTempDir();
// Playwright puts its profile under os.tmpdir(), which reads TMPDIR; both
// Chromium launches inherit it. If the dir could not be made, use /tmp as before.
process.env.TMPDIR = runTempDir ?? RUN_TEMP_BASE;

const csp = "default-src 'none'; script-src 'unsafe-inline' 'unsafe-eval' blob:; worker-src blob:; img-src data: blob:; style-src 'unsafe-inline'";
const documentHtml = `<!doctype html><meta http-equiv="Content-Security-Policy" content="${csp}"><title>Unbound code sandbox</title>`;
let activeBrowser;
process.on('SIGTERM', () => {
  if (!activeBrowser) process.exit(0);
  activeBrowser.close().finally(() => process.exit(0));
});

// No page data is exposed to Node except the one JSON reply. Every invocation
// gets a new browser context, and the parent kills this process on deadline.
async function execute({ code, inputs, chromium: executablePath, rpc, stdlib, pdf, pdfWorker, xlsx }, toolRpc) {
  if (typeof code !== 'string' || code.length > 40_000 || !Array.isArray(inputs) || inputs.length > 10) {
    throw new Error('invalid_request');
  }
  if (inputs.reduce((total, input) => total + Buffer.from(input.base64 ?? '', 'base64').length, 0) > 20 * 1024 * 1024) {
    throw new Error('input_limit_exceeded');
  }
  const browser = await chromium.launch({
    executablePath, chromiumSandbox: true, headless: true,
    // TMPDIR is this run's short dir under /tmp (see RUN_TEMP_BASE).
    env: { ...process.env },
  });
  activeBrowser = browser;
  try {
    const context = await browser.newContext({
      offline: true, javaScriptEnabled: true, serviceWorkers: 'block',
      acceptDownloads: false,
    });
    await context.route('**/*', route => route.abort());
    const page = await context.newPage();
    if (rpc) await page.exposeFunction('ub_tool', toolRpc);
    await page.goto('about:blank');
    await page.setContent(documentHtml);
    return await page.evaluate(async ({ code, inputs, rpc, stdlib, pdf, pdfWorker, xlsx }) => {
      // Chromium reports a queued beacon as successful even when its network
      // request is aborted. Make the API report the actual sandbox outcome.
      Object.defineProperty(Navigator.prototype, 'sendBeacon', { value: () => false });
      const started = performance.now();
      const encoder = new TextEncoder();
      const decoder = new TextDecoder('utf-8', { fatal: true });
      const maxOutput = 10 * 1024 * 1024;
      const maxText = rpc ? 5_000_000 : 32 * 1024;
      const entries = [];
      let consoleBytes = 0;
      let outputBytes = 0;
      const safeText = value => {
        try { return typeof value === 'string' ? value : JSON.stringify(value) ?? String(value); }
        catch { return '[unserializable]'; }
      };
      const capturedConsole = {};
      for (const level of ['log', 'info', 'warn', 'error']) {
        capturedConsole[level] = (...args) => {
          if (consoleBytes >= maxText) return;
          let text = args.map(safeText).join(' ');
          const available = maxText - consoleBytes;
          if (encoder.encode(text).length > available) {
            const marker = '[truncated]';
            if (available <= marker.length) return;
            // Console prefixes may end inside a code point; a fresh decoder
            // leaves strict workspace input decoding unaffected.
            text = new TextDecoder('utf-8', { fatal: true }).decode(encoder.encode(text).subarray(0, available - marker.length), { stream: true }) + marker;
          }
          consoleBytes += encoder.encode(text).length;
          entries.push({ level, text });
        };
      }
      const fromBase64 = value => Uint8Array.from(atob(value), c => c.charCodeAt(0));
      const toBase64 = bytes => {
        let result = '';
        for (let offset = 0; offset < bytes.length; offset += 0x8000) {
          result += String.fromCharCode(...bytes.subarray(offset, offset + 0x8000));
        }
        return btoa(result);
      };
      const files = Object.freeze(inputs.map(input => Object.freeze({
        name: input.name, mime_type: input.mime_type, bytes: input.bytes,
      })));
      const find = name => {
        const match = inputs.find(input => input.name === name);
        if (!match) throw new Error('Input file not found');
        return fromBase64(match.base64);
      };
      const outputs = [];
      const ub = Object.freeze({
        files,
        readBytes: async name => find(name),
        readText: async name => decoder.decode(find(name)),
        readJson: async name => JSON.parse(decoder.decode(find(name))),
        writeFile: (name, content, mimeType) => {
          if (rpc) throw new Error('Use tools.write_file in execute_code');
          if (outputs.length >= 10) throw new Error('Too many output files');
          if (typeof name !== 'string') throw new TypeError('File name must be text');
          const safe = name.replaceAll('\\', '/').split('/').pop().replace(/[\x00-\x1f\x7f]/g, '').trim();
          if (!safe || safe === '.' || safe === '..' || safe.length > 120) throw new Error('Invalid output file name');
          const isText = typeof content === 'string';
          if (!isText && !(content instanceof Uint8Array)) throw new TypeError('Content must be text or Uint8Array');
          const bytes = isText ? encoder.encode(content) : content;
          if (outputBytes + bytes.length > maxOutput) throw new Error('Output files exceed 10 MB');
          outputBytes += bytes.length;
          const mime = typeof mimeType === 'string' && mimeType.length <= 100 && /^[a-z0-9.+-]+\/[a-z0-9.+-]+$/i.test(mimeType)
            ? mimeType : (isText ? 'text/plain' : 'application/octet-stream');
          outputs.push({ name: safe, mime_type: mime, bytes: bytes.length, base64: toBase64(bytes), is_text: isText });
        },
      });
      Object.defineProperty(globalThis, 'ub', { value: ub, writable: false, configurable: false });
      const tools = rpc ? Object.freeze(new Proxy({}, {
        get: (_, name) => async args => {
          if (typeof name !== 'string' || !args || typeof args !== 'object' || Array.isArray(args)) throw new TypeError('Tool arguments must be an object');
          const reply = await globalThis.ub_tool(name, args);
          if (reply && reply.error) throw new Error(String(reply.error));
          return reply;
        },
      })) : undefined;
      const print = (...args) => capturedConsole.log(...args);
      try {
        const pdfPrelude = pdf ? `const pdfModuleUrl=URL.createObjectURL(new Blob([pdf],{type:'text/javascript'})); const pdfWorkerUrl=URL.createObjectURL(new Blob([pdfWorker],{type:'text/javascript'})); const PDFJS=await import(pdfModuleUrl); PDFJS.GlobalWorkerOptions.workerSrc=pdfWorkerUrl;` : '';
        const value = await new Function('ub', 'console', 'tools', 'print', 'pdf', 'pdfWorker', `return (async () => {\n${pdfPrelude}\n${stdlib || ''}\n${xlsx || ''}\n${code}\n})()`)(ub, capturedConsole, tools, print, pdf, pdfWorker);
        let result = value === undefined ? null : value;
        const serialized = JSON.stringify(result);
        if (serialized === undefined) result = null;
        else if (encoder.encode(serialized).length > maxText) result = '[truncated: result exceeded 32 KB]';
        else result = JSON.parse(serialized);
        return { ok: true, result, console: entries, stdout: rpc ? entries.map(x => x.text).join('\n') : null, output_files: outputs, elapsed_ms: Math.round(performance.now() - started), timed_out: false };
      } catch (error) {
        const stack = String(error?.stack ?? '');
        const location = stack.match(/<anonymous>:(\d+):(\d+)/);
        return { ok: false, result: null, console: entries, stdout: rpc ? entries.map(x => x.text).join('\n') : null, output_files: [],
          error: { name: String(error?.name ?? 'Error').slice(0, 80), message: String(error?.message ?? error).slice(0, 600),
            ...(location ? { line: Math.max(1, Number(location[1]) - 3), column: Number(location[2]) } : {}) },
          elapsed_ms: Math.round(performance.now() - started), timed_out: false };
      }
    }, { code, inputs, rpc, stdlib, pdf, pdfWorker, xlsx });
  } finally {
    await browser.close();
    activeBrowser = undefined;
  }
}

const fixedPdfMode = process.argv[2] === 'fixed-pdf';
async function executeFixedPdf(request, emitChunk) {
  const { validFixedPdfInput } = await import('./code_process_owner.mjs');
  if (!fixedPdfMode || !validFixedPdfInput(request)) throw new Error('invalid_fixed_pdf');
  const browser = await chromium.launch({ executablePath: request.chromium,
    chromiumSandbox: true, headless: true });
  activeBrowser = browser;
  try {
    const context = await browser.newContext({ offline: true, javaScriptEnabled: true,
      serviceWorkers: 'block', acceptDownloads: false });
    await context.route('**/*', route => route.abort());
    const page = await context.newPage();
    await page.exposeFunction('ub_fixed_pdf_chunk', emitChunk);
    await page.goto('about:blank');
    await page.setContent(`<!doctype html><meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src blob:; worker-src blob:">`);
    return await page.evaluate(async request => {
      Object.defineProperty(Navigator.prototype, 'sendBeacon', { value: () => false });
      const url = URL.createObjectURL(new Blob([request.parser], { type: 'text/javascript' }));
      try {
        const { extractFixedPdf } = await import(url);
        const binary = atob(request.base64);
        const bytes = new Uint8Array(binary.length);
        for (let index = 0; index < binary.length; index++) {
          bytes[index] = binary.charCodeAt(index);
        }
        return await extractFixedPdf({ bytes,
          pdf: request.pdf, pdfWorker: request.pdfWorker }, globalThis.ub_fixed_pdf_chunk);
      } finally { URL.revokeObjectURL(url); }
    }, request);
  } finally {
    await browser.close(); activeBrowser = undefined;
  }
}

const lines = createInterface({ input: process.stdin, crlfDelay: Infinity });
const pending = new Map();
let rpcId = 0;
let fixedExecutionSent = false, fixedAck;
const emitFixedChunk = frame => new Promise((resolve, reject) => {
  if (fixedAck || frame.type !== 'pdf_chunk' || !Number.isSafeInteger(frame.index) ||
      typeof frame.text !== 'string' || Buffer.byteLength(frame.text) > 65536 ||
      Buffer.byteLength(JSON.stringify(frame)) > 524288) { reject(new Error('invalid_pdf_chunk')); return; }
  fixedAck = { index: frame.index, resolve };
  process.stdout.write(`${JSON.stringify(frame)}\n`);
});
const toolRpc = (tool, args) => new Promise(resolve => {
  const id = ++rpcId;
  pending.set(id, resolve);
  process.stdout.write(`${JSON.stringify({ type: 'tool_rpc', id, tool, args })}\n`);
});
lines.on('line', async line => {
  let id = null;
  try {
    const request = JSON.parse(line);
    if (fixedPdfMode) {
      if (request.type === 'pdf_ack') {
        if (!fixedAck || request.index !== fixedAck.index || Object.keys(request).length !== 2) throw new Error('invalid_pdf_ack');
        const ack = fixedAck; fixedAck = undefined; ack.resolve(); return;
      }
      if (fixedExecutionSent) throw new Error('extra_pdf_execution');
      fixedExecutionSent = true;
      const result = await executeFixedPdf(request, emitFixedChunk);
      process.stdout.write(`${JSON.stringify(result)}\n`); return;
    }
    if (request.type === 'fixed_pdf') throw new Error('invalid_execution');
    if (request.type === 'tool_rpc_result') {
      const resolve = pending.get(request.id);
      if (resolve) { pending.delete(request.id); resolve(request.result); }
      return;
    }
    id = request.id;
    const result = await execute(request, toolRpc);
    process.stdout.write(`${JSON.stringify({ id, ...result })}\n`);
  } catch (error) {
    if (fixedPdfMode) { process.stderr.write('fixed_pdf_failed\n'); process.exitCode = 1; lines.close(); process.stdin.destroy(); return; }
    process.stdout.write(`${JSON.stringify({ id, ok: false, result: null, console: [], output_files: [],
      error: { name: 'SandboxError', message: 'The sandbox could not start.' }, elapsed_ms: 0, timed_out: false })}\n`);
    process.stderr.write('sandbox_launch_failed\n');
  }
});
