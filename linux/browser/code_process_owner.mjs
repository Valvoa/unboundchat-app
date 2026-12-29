// Trusted Linux guardian. User JavaScript never runs in this process.
import { spawn } from 'node:child_process';
import { constants, openSync, closeSync, readFileSync, fstatSync, statSync, readlinkSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = dirname(fileURLToPath(import.meta.url));
const MEMORY = 2 * 1024 * 1024 * 1024;
const TASKS = 128;
const MAX_INPUT = 64 * 1024 * 1024;
const MAX_OUTPUT = 16 * 1024 * 1024;
const STAGES = new Set(['launch', 'input', 'output', 'monitor', 'admission',
  'controlAdmission', 'verifyBeforePause', 'freeze', 'verifyAfterPause', 'frozenReadback',
  'verifyBeforeResume', 'thaw', 'verifyAfterResume', 'thawedReadback', 'repair',
  'retireVerify', 'retireThaw', 'retireSignal', 'retireBirthJoin', 'retireStop', 'retireWrapperJoin', 'unexpected']);
const REASONS = new Map([
  ['owner-proof-absent', 'proofAbsent'], ['owner-proof-lost', 'proofLost'],
  ['owner-control-unavailable', 'controlUnavailable'], ['owner-freezer-unproved', 'freezerUnproved'],
  ['owner-launch-unproved', 'launchUnproved'], ['owner-caps-unproved', 'capsUnproved'],
  ['owner-input-bound', 'inputBound'], ['owner-output-bound', 'outputBound'],
  ['owner-invalid-output', 'invalidOutput'], ['owner-birth-bound', 'birthBound'],
  ['owner-admission-closed', 'admissionClosed'], ['owner-control-refused', 'controlRefused'],
  ['owner-invalid-execution', 'invalidExecution'], ['owner-extra-execution', 'extraExecution'],
  ['owner-queue-bound', 'queueBound'], ['owner-invalid-message', 'invalidMessage'],
  ['owner-repair-unproved', 'repairUnproved'], ['owner-repair-invalid', 'repairInvalid'],
  ['owner-resource-proof-absent', 'resourceProofAbsent'], ['owner-retirement-proof-lost', 'retirementProofLost'],
  ['owner-thaw-unproved', 'thawUnproved'], ['owner-kill-unproved', 'killUnproved'],
  ['owner-retirement-deadline', 'timedOut'],
]);
function failureCategory(error, stage) {
  const reason = REASONS.get(error?.message) ??
    (error?.code === 'ENOENT' ? 'kernelReadUnavailable' : error?.code === 'EPIPE' ? 'pipeUnavailable' : 'unavailable');
  return { stage: STAGES.has(stage) ? stage : 'unexpected', reason };
}

const delay = ms => new Promise(resolve => setTimeout(resolve, ms));
const sameBirth = (pid, birth) => {
  try { return processBirth(pid) === birth; } catch { return false; }
};
export function processBirth(pid) {
  const text = readFileSync(`/proc/${pid}/stat`, 'utf8');
  return text.slice(text.lastIndexOf(')') + 2).split(' ')[19];
}
// A removed path answers ENOENT; a file of a group removed after it was
// opened through the pinned descriptor answers ENODEV from kernfs.
const removedRead = error => error.code === 'ENOENT' || error.code === 'ENODEV';
function events(text) {
  return Object.fromEntries(text.trim().split('\n').map(line => line.split(' ')));
}
function durationUsec(text) {
  if (/^\d+$/.test(text)) return Number(text);
  let total = 0;
  const scales = { d: 86400000000, h: 3600000000, min: 60000000, s: 1000000, ms: 1000, us: 1 };
  for (const item of text.trim().split(/\s+/)) {
    const match = /^(\d+(?:\.\d+)?)(d|h|min|s|ms|us)$/.exec(item);
    if (!match) return NaN;
    total += Number(match[1]) * scales[match[2]];
  }
  return total;
}
function safeEnvironment() {
  const uid = process.getuid();
  return { PATH: '/usr/bin:/bin', LANG: 'C.UTF-8',
    XDG_RUNTIME_DIR: `/run/user/${uid}`,
    DBUS_SESSION_BUS_ADDRESS: `unix:path=/run/user/${uid}/bus` };
}
async function command(args, allowFailure = false) {
  const child = spawn('/usr/bin/systemctl', ['--user', ...args],
    { env: safeEnvironment(), stdio: ['ignore', 'pipe', 'ignore'] });
  let text = '', overflow = false;
  child.stdout.on('data', bytes => {
    if (Buffer.byteLength(text) + bytes.length > 65536) overflow = true;
    else text += bytes.toString('utf8');
  });
  let expired = false;
  const timer = setTimeout(() => { expired = true; child.kill('SIGKILL'); }, 5000);
  let code;
  try {
    code = await new Promise((resolve, reject) => {
      child.once('error', reject); child.once('close', resolve);
    });
  } finally { clearTimeout(timer); }
  if (expired) {
    const error = new Error('owner-retirement-deadline');
    error.code = 'ETIMEDOUT'; throw error;
  }
  if (overflow || (!allowFailure && code !== 0)) throw new Error('owner-control-unavailable');
  return { code, text };
}
async function show(unit) {
  const { text } = await command(['show', unit, '--property=InvocationID,MainPID,ControlGroup,Description,MemoryMax,MemorySwapMax,TasksMax,RuntimeMaxUSec,Delegate']);
  return Object.fromEntries(text.trim().split('\n').map(line => {
    const n = line.indexOf('='); return [line.slice(0, n), line.slice(n + 1)];
  }));
}

// The launch owner selects this mode; ordinary code cannot upgrade itself.
export function validFixedPdfInput(data) {
  if (!data || Object.keys(data).sort().join(',') !==
      'base64,bytes,chromium,id,parser,pdf,pdfWorker,type' ||
      data.id !== 1 || data.type !== 'fixed_pdf' ||
      !Number.isSafeInteger(data.bytes) || data.bytes < 0 || data.bytes > 25 * 1024 * 1024 ||
      typeof data.base64 !== 'string' || typeof data.chromium !== 'string' ||
      ![data.parser, data.pdf, data.pdfWorker].every(value => typeof value === 'string' && value.length <= 4 * 1024 * 1024)) return false;
  const bytes = Buffer.from(data.base64, 'base64');
  return bytes.length === data.bytes && bytes.toString('base64') === data.base64;
}

export class CodeProcessOwner {
  // Hooks and alternate child are available only to imported local fixtures.
  // The production CLI below always selects the bundled sibling sandbox.
  constructor({ nonce, lifetimeMs, emit, sandbox = resolve(HERE, 'sandbox.mjs'),
    afterSpawn = null, afterReady = null, beforeControl = null, sandboxArgs = [], fixedPdf = false }) {
    if (!/^[a-f0-9]{32}$/.test(nonce) || !Number.isSafeInteger(lifetimeMs) ||
        lifetimeMs < 1000 || lifetimeMs > 86400000 + 300000 + 60000) {
      throw new Error('owner-invalid-contract');
    }
    this.fixedPdf = fixedPdf; this.pdfNextFrame = 0; this.pdfPendingAck = null; this.pdfTerminal = false;
    this.unit = `unboundchat-code-${nonce}.service`;
    this.nonce = nonce; this.lifetimeMs = lifetimeMs; this.emit = emit;
    this.sandbox = sandbox; this.sandboxArgs = sandboxArgs; this.afterSpawn = afterSpawn; this.afterReady = afterReady; this.beforeControl = beforeControl;
    this.closing = false; this.paused = false; this.launched = false;
    this.controlTail = Promise.resolve(); this.pendingControls = 0;
    this.queued = []; this.queuedBytes = 0; this.executionSent = false;
    this.births = new Map(); this.retiredBirthCount = 0; this.recentRetiredBirths = [];
    this.lastMemory = null; this.receipt = null; this.fd = null;
    this.retired = false; this.failure = null; this.readyEmitted = false; this.lastLedger = null;
  }
  kernel(name) { return readFileSync(`/proc/self/fd/${this.fd}/${name}`, 'utf8').trim(); }
  pruneBirths() {
    for (const [key, birth] of this.births) {
      if (sameBirth(birth.pid, birth.birth)) continue;
      this.births.delete(key);
      this.retiredBirthCount++;
      this.recentRetiredBirths.push(birth);
      if (this.recentRetiredBirths.length > TASKS) this.recentRetiredBirths.shift();
    }
  }
  captureBirths() {
    this.pruneBirths();
    for (const line of this.kernel('cgroup.procs').split('\n')) {
      const pid = Number(line); if (!pid) continue;
      let birth, membership;
      try {
        birth = processBirth(pid);
        membership = readFileSync(`/proc/${pid}/cgroup`, 'utf8');
        if (processBirth(pid) !== birth) continue;
      } catch (error) {
        if (error.code === 'ENOENT' || error.code === 'ESRCH') continue;
        throw error;
      }
      if (!membership.split('\n').includes(`0::${this.receipt.cgroup.slice('/sys/fs/cgroup'.length)}`)) {
        // Do not bind a reused/foreign PID from a stale cgroup.procs read.
        // Already recorded live births remain debt until their actual exit.
        continue;
      }
      const key = `${pid}:${birth}`;
      if (this.births.has(key)) continue;
      this.pruneBirths();
      if (this.births.size >= TASKS) {
        // pids charges survive until task release, including unreaped zombies.
        // Overflow therefore indicates broken membership/resource authority.
        // Preserve the exact new debt in the error; never report retirement.
        const error = new Error('owner-birth-bound');
        error.birth = { pid, birth }; this.failure ??= error; throw error;
      }
      this.births.set(key, { pid, birth });
    }
    // Retain the bounded trusted handoff outside this guardian's RAM before
    // control/refund can be acknowledged. Sandbox stdout uses another channel.
    const liveBirths = Array.from(this.births.values(), item => ({ ...item }));
    this.receipt.liveBirths = liveBirths;
    const ledger = JSON.stringify(liveBirths);
    if (ledger !== this.lastLedger) this.receipt.ledgerRevision = (this.receipt.ledgerRevision ?? 0) + 1;
    if (this.readyEmitted && ledger !== this.lastLedger) {
      this.emit({ channel: 'owner', event: 'birthLedger', unit: this.unit,
        nonce: this.nonce, invocation: this.receipt.invocation,
        cgroup: this.receipt.cgroup, dev: this.receipt.dev, ino: this.receipt.ino,
        guardianPid: this.receipt.guardianPid, guardianBirth: this.receipt.guardianBirth,
        ledgerRevision: this.receipt.ledgerRevision, liveBirths });
    }
    this.lastLedger = ledger;
  }
  sampleMemory() {
    this.lastMemory = { memoryPeak: this.kernel('memory.peak'),
      memoryEvents: events(this.kernel('memory.events')) };
    this.receipt.lastMemory = this.lastMemory;
  }
  async verify({ allowRemoved = false, sample = true } = {}) {
    if (!this.receipt || this.fd === null) throw new Error('owner-proof-absent');
    const own = this.receipt;
    // systemd properties and kernel/proc reads are not one atomic snapshot.
    // Retirement alone may re-read once after observed exit/removal; foreign
    // identity and inode changes never receive a retry or an exemption.
    for (let attempt = 0; attempt < 2; attempt++) {
      const info = await show(this.unit), pinned = fstatSync(this.fd, { bigint: true });
      if (info.InvocationID !== own.invocation || info.Description !== `UnboundChat code ${this.nonce}` ||
          info.Delegate !== 'no' || String(pinned.dev) !== own.dev || String(pinned.ino) !== own.ino ||
          (Number(info.MainPID) !== 0 && Number(info.MainPID) !== own.mainPid)) throw new Error('owner-proof-lost');
      let stat;
      try { stat = statSync(own.cgroup, { bigint: true }); }
      catch (error) {
        if (!allowRemoved || error.code !== 'ENOENT' ||
            readlinkSync(`/proc/self/fd/${this.fd}`) !== own.cgroup + ' (deleted)') throw new Error('owner-proof-lost');
        if (info.MainPID === '0' && info.ControlGroup === '') {
          return { ...info, kernelGroupRemoved: { kind: 'kernelGroupRemoved',
            dev: own.dev, ino: own.ino, originalPathAbsent: true, pinnedLinkDeleted: true,
            invocation: own.invocation, mainPid: 0, controlGroup: '' } };
        }
        // The original removed inode is proved, but an earlier show reply may
        // precede systemd's completed exit/CG metadata transition. Join a fresh
        // actual reply; never accept the stale reply as retirement proof.
        if (attempt === 0 && `/sys/fs/cgroup${info.ControlGroup}` === own.cgroup) continue;
        throw new Error('owner-proof-lost');
      }
      if (`/sys/fs/cgroup${info.ControlGroup}` !== own.cgroup ||
          String(stat.dev) !== own.dev || String(stat.ino) !== own.ino) throw new Error('owner-proof-lost');
      if (Number(info.MainPID) !== 0 && !sameBirth(own.mainPid, own.mainBirth)) {
        if (allowRemoved && attempt === 0) continue;
        throw new Error('owner-proof-lost');
      }
      if (sample) { this.captureBirths(); this.sampleMemory(); }
      return info;
    }
    throw new Error('owner-proof-lost');
  }
  async retirementProof({ stopped = false } = {}) {
    if (stopped) return this.stoppedRetirementProof();
    let info;
    try { info = await this.verify({ allowRemoved: true }); }
    catch (error) {
      if (!removedRead(error)) throw error;
      // A directory may disappear between stat and the actual kernel reads.
      // Re-read unit identity and the pinned inode, never infer from ENOENT.
      info = await this.verify({ allowRemoved: true });
    }
    if (info.kernelGroupRemoved) return info.kernelGroupRemoved;
    try {
      const state = events(this.kernel('cgroup.events'));
      if (state.populated !== '0') return null;
      return { kind: 'populatedZero', freeze: this.kernel('cgroup.freeze'), events: state };
    } catch (error) {
      if (!removedRead(error)) throw error;
      const removed = await this.verify({ allowRemoved: true });
      if (!removed.kernelGroupRemoved) throw error;
      return removed.kernelGroupRemoved;
    }
  }
  stoppedRetirementProof() {
    const own = this.receipt;
    if (!own || this.fd === null || this.stoppedInvocation !== own.invocation) {
      throw new Error('owner-proof-absent');
    }
    // Stop may unload systemd's unit metadata. Its actual acknowledged stop
    // permits re-reading only the original pinned inode, never a replacement.
    for (let attempt = 0; attempt < 2; attempt++) {
      const pinned = fstatSync(this.fd, { bigint: true });
      if (String(pinned.dev) !== own.dev || String(pinned.ino) !== own.ino) throw new Error('owner-proof-lost');
      let stat;
      try { stat = statSync(own.cgroup, { bigint: true }); }
      catch (error) {
        if (error.code !== 'ENOENT' ||
            readlinkSync(`/proc/self/fd/${this.fd}`) !== own.cgroup + ' (deleted)') throw error;
        return { kind: 'stoppedKernelGroupRemoved', unitStopped: true,
          dev: own.dev, ino: own.ino, invocation: own.invocation,
          originalPathAbsent: true, pinnedLinkDeleted: true };
      }
      if (String(stat.dev) !== own.dev || String(stat.ino) !== own.ino) throw new Error('owner-proof-lost');
      try {
        const state = events(this.kernel('cgroup.events'));
        return state.populated === '0' ? { kind: 'populatedZero', unitStopped: true,
          freeze: this.kernel('cgroup.freeze'), events: state } : null;
      } catch (error) {
        if (!removedRead(error) || attempt !== 0) throw error;
      }
    }
    throw new Error('owner-retirement-proof-lost');
  }

  async launch() {
    const args = ['--user', '--pipe', '--wait', '--service-type=exec', '--expand-environment=no',
      `--unit=${this.unit}`, `--description=UnboundChat code ${this.nonce}`,
      '--property=MemoryMax=2G', '--property=MemorySwapMax=0', '--property=TasksMax=128',
      '--property=KillMode=control-group', '--property=RemainAfterExit=yes', '--property=Delegate=no',
      `--property=RuntimeMaxSec=${Math.ceil(this.lifetimeMs / 1000)}`,
      '/usr/bin/env', '-i', 'PATH=/usr/bin:/bin', 'LANG=C.UTF-8', 'TMPDIR=/tmp',
      process.execPath, this.sandbox, ...this.sandboxArgs];
    this.wrapper = spawn('/usr/bin/systemd-run', args,
      { env: safeEnvironment(), stdio: ['pipe', 'pipe', 'ignore'] });
    this.launched = true;
    this.wrapperExit = new Promise((resolve, reject) => {
      this.wrapper.once('error', reject); this.wrapper.once('close', resolve);
    });
    // Observe immediately; close() joins the original future rather than a timeout surrogate.
    this.wrapperExit.catch(error => { this.failure ??= error; });
    this.wrapperBirth = this.wrapper.pid ? processBirth(this.wrapper.pid) : null;
    this.wrapper.stdin.on('error', error => { if (!this.closing) this.fail(error, 'input'); });
    let output = Buffer.alloc(0);
    this.wrapper.stdout.on('data', bytes => {
      if (this.closing) return;
      output = Buffer.concat([output, bytes]);
      if (output.length > MAX_OUTPUT) { this.fail(new Error('owner-output-bound'), 'output'); return; }
      let split;
      while ((split = output.indexOf(10)) >= 0) {
        const line = output.subarray(0, split); output = output.subarray(split + 1);
        try {
          const data = JSON.parse(line.toString('utf8'));
          if (this.fixedPdf) {
            if (this.pdfTerminal || this.pdfPendingAck !== null) throw new Error('owner-invalid-output');
            if (data.type === 'pdf_chunk' && data.index === this.pdfNextFrame &&
                typeof data.text === 'string' && Buffer.byteLength(data.text) <= 65536 && line.length <= 524288) {
              this.pdfPendingAck = this.pdfNextFrame++;
            } else if (data.type === 'pdf_done') this.pdfTerminal = true;
            else throw new Error('owner-invalid-output');
          }
          this.emit({ channel: 'sandbox', data });
        }
        catch { this.fail(new Error('owner-invalid-output'), 'output'); return; }
      }
    });
    if (this.afterSpawn) await this.afterSpawn(this);
    const until = performance.now() + 30000;
    let info;
    while (performance.now() < until) {
      info = await show(this.unit);
      if (info.InvocationID && Number(info.MainPID) && info.ControlGroup) break;
      await delay(20);
    }
    if (!info?.InvocationID || !Number(info.MainPID) || !info.ControlGroup ||
        info.Description !== `UnboundChat code ${this.nonce}` ||
        !info.ControlGroup.startsWith('/') || info.ControlGroup.includes('..')) {
      throw new Error('owner-launch-unproved');
    }
    const cgroup = `/sys/fs/cgroup${info.ControlGroup}`;
    this.fd = openSync(cgroup, constants.O_RDONLY | constants.O_DIRECTORY | constants.O_NOFOLLOW);
    const stat = fstatSync(this.fd, { bigint: true }), mainPid = Number(info.MainPID);
    this.receipt = { unit: this.unit, nonce: this.nonce, invocation: info.InvocationID,
      mainPid, mainBirth: processBirth(mainPid), cgroup, dev: String(stat.dev), ino: String(stat.ino),
      guardianPid: process.pid, guardianBirth: processBirth(process.pid), directoryFd: this.fd,
      wrapperPid: this.wrapper.pid, wrapperBirth: processBirth(this.wrapper.pid) };
    if (info.MemoryMax !== String(MEMORY) || info.MemorySwapMax !== '0' || info.TasksMax !== String(TASKS) || info.Delegate !== 'no' ||
        this.kernel('memory.max') !== String(MEMORY) || this.kernel('memory.swap.max') !== '0' ||
        this.kernel('pids.max') !== '128' || durationUsec(info.RuntimeMaxUSec) !== Math.ceil(this.lifetimeMs / 1000) * 1000000) {
      throw new Error('owner-caps-unproved');
    }
    await this.verify();
    if (this.afterReady) await this.afterReady(this);
    if (!this.closing) {
      this.emit({ channel: 'owner', event: 'ready', receipt: this.receipt });
      this.readyEmitted = true;
      this.monitor = setInterval(() => {
        try { this.captureBirths(); }
        catch (error) { this.fail(error, 'monitor'); }
      }, 100);
    }
  }
  start() {
    this.launchFuture = this.launch();
    this.launchFuture.catch(error => this.fail(error, 'launch'));
    return this.launchFuture;
  }
  fail(error, stage = 'unexpected') {
    this.failure ??= error;
    this.emit({ channel: 'owner', event: 'revoked', ...failureCategory(error, stage) });
    this.close().catch(() => { this.emit({ channel: 'owner', event: 'unknown' }); });
  }
  send(data) {
    if (this.closing || !this.receipt) throw new Error('owner-admission-closed');
    const text = JSON.stringify(data) + '\n', size = Buffer.byteLength(text);
    if (size > MAX_INPUT) throw new Error('owner-input-bound');
    if (!this.executionSent) {
      if (this.fixedPdf ? !validFixedPdfInput(data) :
          data?.id !== 1 || typeof data.code !== 'string' || data.type === 'fixed_pdf') {
        throw new Error('owner-invalid-execution');
      }
      this.executionSent = true;
    } else if (this.fixedPdf) {
      if (Object.keys(data ?? {}).sort().join(',') !== 'index,type' ||
          data?.type !== 'pdf_ack' || this.pdfPendingAck === null || data.index !== this.pdfPendingAck) {
        throw new Error('owner-extra-execution');
      }
      this.pdfPendingAck = null;
    } else if (data?.type !== 'tool_rpc_result') throw new Error('owner-extra-execution');
    if (this.paused) {
      if (this.queuedBytes + size > MAX_OUTPUT) throw new Error('owner-queue-bound');
      this.queued.push(text); this.queuedBytes += size;
    } else this.wrapper.stdin.write(text);
  }
  control(id, action) {
    if (!Number.isSafeInteger(id) || id < 1 || this.pendingControls >= 8 ||
        !['pause', 'resume'].includes(action) || this.closing) return Promise.reject(new Error('owner-control-refused'));
    this.pendingControls++;
    const operation = this.controlTail.then(async () => {
      let stage = 'controlAdmission';
      try {
        if (this.closing) throw new Error('owner-admission-closed');
        if (this.beforeControl) await this.beforeControl(action);
        stage = action === 'pause' ? 'verifyBeforePause' : 'verifyBeforeResume';
        await this.verify();
        if (action === 'pause') {
          this.paused = true; // Close pipe admission before the asynchronous freezer operation.
          stage = 'freeze';
          await command(['freeze', this.unit]);
        } else {
          this.paused = true; // Keep pipe delivery closed until actual thaw proof.
          stage = 'thaw';
          await command(['thaw', this.unit]);
        }
        stage = action === 'pause' ? 'verifyAfterPause' : 'verifyAfterResume';
        await this.verify();
        stage = action === 'pause' ? 'frozenReadback' : 'thawedReadback';
        const frozen = action === 'pause' ? '1' : '0';
        if (this.kernel('cgroup.freeze') !== frozen || events(this.kernel('cgroup.events')).frozen !== frozen) {
          throw new Error('owner-freezer-unproved');
        }
        if (action === 'resume' && !this.closing) {
          this.paused = false;
          for (const text of this.queued) this.wrapper.stdin.write(text);
          this.queued = []; this.queuedBytes = 0;
        }
        this.emit({ channel: 'owner', event: action, id });
      } catch (error) { error.ownerStage = stage; throw error; }
    });
    this.controlTail = operation.catch(error => { this.failure ??= error; });
    return operation.finally(() => { this.pendingControls--; });
  }
  close() {
    if (this.retired) return Promise.resolve();
    if (this.closeFuture) return this.closeFuture;
    this.closing = true; this.paused = false; this.queued = []; this.queuedBytes = 0;
    this.emit({ channel: 'owner', event: 'revoked' });
    this.closeFuture = this.retire().catch(error => {
      // Keep in-flight callers joined, but let the owner retry UNKNOWN cleanup.
      this.closeFuture = undefined;
      throw error;
    });
    return this.closeFuture;
  }
  async retire() {
    try {
      await this.retireScope();
    } catch (error) {
      const failedStage = this.retirementStage;
      this.retirementDeadline = performance.now() + 5000;
      try {
        // A failed read is not retirement. Reconcile the original pinned scope
        // before stopping its unit; never stop a foreign/replaced invocation.
        this.retirementStage = 'retireVerify';
        if (this.stoppedInvocation === this.receipt?.invocation) {
          await this.finishRetirement({ stopped: true });
        } else {
          await this.verify({ allowRemoved: true, sample: false });
          await this.finishRetirement({ repair: true });
        }
      } catch (cleanupError) {
        await this.joinFailedWrapper();
        throw cleanupError;
      }
      this.retirementStage = failedStage;
      throw error;
    }
  }
  async joinFailedWrapper() {
    if (!this.wrapper) {
      const own = this.receipt;
      if (own && sameBirth(own.wrapperPid, own.wrapperBirth)) {
        try { process.kill(own.wrapperPid, 'SIGKILL'); }
        catch (error) {
          // Stop may reap the wrapper between the birth read and signal.
          // The caller still joins birth disappearance before retirement.
          if (error.code !== 'ESRCH') throw error;
        }
      }
      return;
    }
    // The pipe wrapper is our own child, outside the unit. Its death does not
    // prove unit retirement. Destroy inherited pipes too, so an unproved unit
    // cannot keep the guardian's wrapper join alive through an open stdout FD.
    this.wrapper.stdin.destroy();
    this.wrapper.stdout.destroy();
    if (this.wrapperBirth && sameBirth(this.wrapper.pid, this.wrapperBirth)) {
      this.wrapper.kill('SIGKILL');
    }
    await this.wrapperExit;
  }
  checkRetirementDeadline() {
    if (performance.now() < this.retirementDeadline) return;
    const error = new Error('owner-retirement-deadline');
    error.code = 'ETIMEDOUT'; throw error;
  }
  async retireScope() {
    // EOF can arrive while systemd-run is still creating its unit. Join capture first.
    if (this.launchFuture) {
      try { await this.launchFuture; } catch (error) { this.failure ??= error; }
    }
    await this.controlTail;
    clearInterval(this.monitor);
    this.retirementDeadline = performance.now() + 5000;
    if (!this.receipt) {
      if (this.launched) throw new Error('owner-launch-retirement-unknown');
      return;
    }
    if (this.stoppedInvocation === this.receipt.invocation) {
      await this.finishRetirement({ stopped: true });
      return;
    }
    this.retirementStage = 'retireVerify';
    let kernelRetirement = await this.retirementProof();
    if (!kernelRetirement) {
      this.retirementStage = 'retireThaw';
      const thaw = await command(['thaw', this.unit], true);
      // The last process may exit during thaw. Reconcile only the same pinned
      // group rather than reading a now-removed cgroup.events forever.
      this.retirementStage = 'retireVerify';
      kernelRetirement = await this.retirementProof();
      if (!kernelRetirement) {
        if (thaw.code !== 0) throw new Error('owner-thaw-unproved');
        if (this.kernel('cgroup.freeze') !== '0' || events(this.kernel('cgroup.events')).frozen !== '0') {
          throw new Error('owner-thaw-unproved');
        }
        this.retirementStage = 'retireSignal';
        await command(['kill', '--kill-whom=all', '--signal=SIGTERM', this.unit], true);
        this.retirementStage = 'retireVerify';
        const grace = performance.now() + 2000;
        while (!(kernelRetirement = await this.retirementProof()) && performance.now() < grace) await delay(20);
        if (!kernelRetirement) {
          await this.verify();
          this.retirementStage = 'retireSignal';
          const killed = await command(['kill', '--kill-whom=all', '--signal=SIGKILL', this.unit], true);
          this.retirementStage = 'retireVerify';
          kernelRetirement = await this.retirementProof();
          if (killed.code !== 0 && !kernelRetirement) throw new Error('owner-kill-unproved');
        }
        // No timeout or unit state substitutes for the kernel graph proof.
        while (!kernelRetirement) { this.checkRetirementDeadline(); kernelRetirement = await this.retirementProof(); if (!kernelRetirement) await delay(20); }
      }
    }
    await this.finishRetirement();
  }
  async finishRetirement({ repair = false, stopped = false } = {}) {
    let kernelRetirement;
    if (repair) {
      // Identity was re-proved by retire(). Stop even when the next proof read
      // fails too; that failure remains UNKNOWN, but cannot strand --wait.
      try { kernelRetirement = await this.retirementProof(); }
      finally {
        try {
          this.retirementStage = 'retireStop';
          await command(['stop', this.unit]);
          this.stoppedInvocation = this.receipt.invocation;
        } finally { await this.joinFailedWrapper(); }
      }
      stopped = true;
    }
    if (stopped && !kernelRetirement) {
      kernelRetirement = await this.retirementProof({ stopped: true });
    }
    // Empty groups can still have unreaped recorded births. No timer grants
    // retirement credit; it only returns UNKNOWN and starts bounded repair.
    this.retirementStage = 'retireBirthJoin';
    while (this.births.size) {
      this.pruneBirths();
      if (this.births.size) { this.checkRetirementDeadline(); await delay(20); }
    }
    if (!repair && !stopped) {
      this.retirementStage = 'retireVerify';
      kernelRetirement = await this.retirementProof();
    }
    if (!kernelRetirement) throw new Error('owner-retirement-proof-lost');
    if (!stopped) {
      this.retirementStage = 'retireStop';
      await command(['stop', this.unit]);
      this.stoppedInvocation = this.receipt.invocation;
    }
    this.retirementStage = 'retireWrapperJoin';
    // systemd-run is a separate owned process. A wedged pipe must not keep
    // the guardian alive after the exact unit has been stopped.
    await this.joinFailedWrapper();
    if (!this.wrapperExit) {
      while (sameBirth(this.receipt.wrapperPid, this.receipt.wrapperBirth)) {
        this.checkRetirementDeadline(); await delay(20);
      }
    }
    if (this.failure?.message === 'owner-birth-bound') throw this.failure;
    if (!this.lastMemory) throw new Error('owner-resource-proof-absent');
    this.retired = true;
    this.emit({ channel: 'owner', event: 'retired', unit: this.unit,
      ...this.lastMemory, memoryCountersProof: kernelRetirement.kind === 'populatedZero' ?
        'emptyPinnedGroup' : 'lastObservedBeforeRemoval', kernelRetirement,
      retiredBirthCount: this.retiredBirthCount, births: this.recentRetiredBirths });
    closeSync(this.fd); this.fd = null;
  }
  async adoptReceipt(receipt) {
    if (receipt.nonce !== this.nonce || receipt.unit !== this.unit ||
        !/^\/sys\/fs\/cgroup\//.test(receipt.cgroup) || receipt.cgroup.includes('..') ||
        !/^[a-f0-9]{32}$/.test(receipt.invocation) ||
        !Number.isSafeInteger(receipt.wrapperPid) || receipt.wrapperPid <= 0 ||
        typeof receipt.wrapperBirth !== 'string' || !/^\d+$/.test(receipt.wrapperBirth) ||
        !Array.isArray(receipt.liveBirths) || receipt.liveBirths.length > TASKS ||
        !Number.isSafeInteger(receipt.ledgerRevision) || receipt.ledgerRevision < 1) throw new Error('owner-repair-invalid');
    try {
      this.fd = openSync(receipt.cgroup, constants.O_RDONLY | constants.O_DIRECTORY | constants.O_NOFOLLOW);
    } catch (error) {
      if (error.code !== 'ENOENT' || !Number.isSafeInteger(receipt.directoryFd) ||
          receipt.directoryFd < 0 || !Number.isSafeInteger(receipt.guardianPid) || receipt.guardianPid <= 0 ||
          typeof receipt.guardianBirth !== 'string' || !/^\d+$/.test(receipt.guardianBirth) ||
          !sameBirth(receipt.guardianPid, receipt.guardianBirth)) throw error;
      // Retain the original removed inode BEFORE signalling a stuck guardian.
      // The exact live birth, FD link and device/inode must all agree.
      const path = `/proc/${receipt.guardianPid}/fd/${receipt.directoryFd}`;
      if (readlinkSync(path) !== receipt.cgroup + ' (deleted)') throw error;
      this.fd = openSync(path, constants.O_RDONLY | constants.O_DIRECTORY);
      const pinned = fstatSync(this.fd, { bigint: true });
      if (!sameBirth(receipt.guardianPid, receipt.guardianBirth) ||
          String(pinned.dev) !== receipt.dev || String(pinned.ino) !== receipt.ino) {
        closeSync(this.fd); this.fd = null; throw new Error('owner-repair-unproved');
      }
    }
    this.receipt = receipt;
    const memory = receipt.lastMemory;
    if (memory && /^\d+$/.test(memory.memoryPeak) && memory.memoryEvents &&
        Object.values(memory.memoryEvents).every(value => typeof value === 'string' && /^\d+$/.test(value))) {
      this.lastMemory = memory;
    }
    for (const item of receipt.liveBirths) {
      if (!Number.isSafeInteger(item?.pid) || item.pid <= 0 ||
          typeof item.birth !== 'string' || !/^\d+$/.test(item.birth)) throw new Error('owner-repair-invalid');
      const key = `${item.pid}:${item.birth}`;
      if (this.births.has(key)) throw new Error('owner-repair-invalid');
      if (sameBirth(item.pid, item.birth)) {
        const membership = readFileSync(`/proc/${item.pid}/cgroup`, 'utf8');
        if (!membership.split('\n').includes(`0::${receipt.cgroup.slice('/sys/fs/cgroup'.length)}`)) {
          throw new Error('owner-repair-unproved');
        }
      }
      this.births.set(key, { pid: item.pid, birth: item.birth });
    }
    await this.verify({ allowRemoved: true });
  }
}

// Production bounded newline reader, exported for local framing fixtures.
// Retain fragments without copying/rescanning an unfinished large input line.
export class CodeOwnerInputFramer {
  constructor(dispatch, isClosing, limit = MAX_INPUT) {
    this.dispatch = dispatch; this.isClosing = isClosing; this.limit = limit;
    this.parts = []; this.pendingBytes = 0;
  }
  push(bytes) {
    if (this.isClosing()) return;
    // Preserve the aggregate cap BEFORE dispatching any line in this chunk.
    if (this.pendingBytes + bytes.length > this.limit) throw new Error('owner-input-bound');
    let start = 0;
    while (start < bytes.length && !this.isClosing()) {
      const split = bytes.indexOf(10, start);
      const end = split < 0 ? bytes.length : split;
      if (end > start) this.parts.push(bytes.subarray(start, end));
      this.pendingBytes += end - start;
      if (split < 0) return;
      const line = Buffer.concat(this.parts, this.pendingBytes);
      this.parts = []; this.pendingBytes = 0;
      this.dispatch(line);
      start = split + 1;
    }
  }
  end() {
    // Unterminated EOF bytes were never a message in the original CLI.
    this.parts = []; this.pendingBytes = 0;
  }
}

async function main() {
  const [mode, nonce, lifetimeText] = process.argv.slice(2);
  if (!['run', 'fixed-pdf', 'retire'].includes(mode)) throw new Error('owner-invalid-mode');
  let outputAlive = true;
  const owner = new CodeProcessOwner({ nonce, lifetimeMs: Number(lifetimeText),
    fixedPdf: mode === 'fixed-pdf',
    sandboxArgs: mode === 'fixed-pdf' ? ['fixed-pdf'] : [],
    emit: value => { if (outputAlive) process.stdout.write(JSON.stringify(value) + '\n'); } });
  let repairReceived = false;
  const finish = () => owner.close().then(() => {
    if (owner.retired) process.exitCode = 0;
    else {
      owner.emit({ channel: 'owner', event: 'unknown', ...failureCategory(owner.failure, 'repair') });
      process.exitCode = 1;
    }
    process.stdin.destroy();
  }, error => {
    owner.emit({ channel: 'owner', event: 'unknown', ...failureCategory(error, owner.retirementStage ?? 'repair') });
    process.exitCode = 1; process.stdin.destroy();
  });
  // App SIGKILL closes its read pipe too. EPIPE must never kill the guardian
  // before the separately owned unit has actually retired.
  process.stdout.on('error', () => { outputAlive = false; finish(); });
  process.stderr.on('error', () => {});
  process.stdin.on('error', finish);
  const input = new CodeOwnerInputFramer(line => {
    try {
      const message = JSON.parse(line.toString('utf8'));
      if (mode === 'retire') {
        if (repairReceived || message.type !== 'retire') throw new Error('owner-repair-invalid');
        repairReceived = true;
        owner.launchFuture = owner.adoptReceipt(message.receipt);
        owner.launchFuture.then(finish, error => { owner.fail(error, 'repair'); finish(); });
      } else if (message.type === 'input') owner.send(message.data);
      else if (message.type === 'close') finish();
      else if (message.type === 'pause' || message.type === 'resume') {
        owner.control(message.id, message.type).catch(error => owner.fail(error, error.ownerStage ?? 'controlAdmission'));
      } else throw new Error('owner-invalid-message');
    } catch (error) { owner.fail(error, 'admission'); }
  }, () => owner.closing);
  process.stdin.on('data', bytes => {
    try { input.push(bytes); }
    catch (error) { owner.fail(error, 'admission'); }
  });
  process.stdin.once('end', () => { input.end(); finish(); });
  process.on('SIGTERM', finish);
  process.on('SIGINT', finish);
  if (mode !== 'retire') owner.start().catch(() => finish());
}
if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main().catch(() => { process.stderr.write('Code process owner unavailable.\n'); process.exitCode = 1; });
}
