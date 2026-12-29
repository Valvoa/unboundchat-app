import { strict as assert } from 'node:assert';
import { access, mkdtemp, readFile, realpath } from 'node:fs/promises';
import { constants as fsConstants } from 'node:fs';
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';
import { NativeOwnerFixture } from './native_owner_fixture.mjs';

const defaultLauncher = process.env.UNBOUND_TEST_LAUNCHER ||
  fileURLToPath(new URL('../launch.sh', import.meta.url));

export const driverPath = process.env.UNBOUND_TEST_DRIVER || fileURLToPath(new URL('../driver.mjs', import.meta.url));

// The production helper mounts private /tmp. Profiles and executable wrappers
// must remain visible there, unlike its FD-admitted download staging directory.
// Match native.test's checkout-local profiles and keep each fixture private.
export async function createBrowserFixtureDirectory(prefix) {
  assert.match(prefix, /^[a-z][a-z0-9-]*-$/);
  const root = await realpath(dirname(fileURLToPath(import.meta.url)));
  assert.ok(root !== '/tmp' && !root.startsWith('/tmp/'),
    'native browser fixtures require a checkout outside the private /tmp mount');
  return mkdtemp(join(root, prefix));
}

// The helper bounds its Chromium launch at 30s (LAUNCH_TIMEOUT_MS in
// driver.mjs). Waiting longer than that for the `initialize` reply means a
// slow start ends in the helper's own verdict and stderr diagnostic instead of
// an anonymous wait expiry; 20s used to cut the launch off mid-flight.
export const INITIALIZE_TIMEOUT_MS = 40_000;
// A native test must outlast its readiness wait plus its own work.
export const NATIVE_TEST_TIMEOUT_MS = 60_000;
const bridgePath = fileURLToPath(new URL(
  '../../../lib/services/agent/browser/browser_page_script.dart',
  import.meta.url,
));
const agentPath = fileURLToPath(new URL(
  '../../../lib/services/agent/browser/browser_page_agent_script.dart',
  import.meta.url,
));

export async function browserIsAvailable(executable = '/snap/bin/chromium') {
  try {
    await access(executable, fsConstants.X_OK);
    return true;
  } catch {
    return false;
  }
}

export async function loadAppBridge(bridgeName) {
  const dart = await readFile(bridgePath, 'utf8');
  const startMarker = "const _browserAgentPageScriptTemplate = r'''\n";
  const start = dart.indexOf(startMarker);
  assert.notEqual(start, -1, 'app bridge template start must exist');
  const sourceStart = start + startMarker.length;
  const end = dart.indexOf("\n''';", sourceStart);
  assert.notEqual(end, -1, 'app bridge template end must exist');
  const template = dart.slice(sourceStart, end);
  assert.equal(
    template.split('__UBC_BRIDGE_KEY__').length,
    2,
    'app bridge must have exactly one key placeholder',
  );
  return template.replace('__UBC_BRIDGE_KEY__', JSON.stringify(bridgeName));
}

export async function loadPageAgent(agentName) {
  const dart = await readFile(agentPath, 'utf8');
  const startMarker = "const browserPageAgentSource = r'''\n";
  const start = dart.indexOf(startMarker);
  assert.notEqual(start, -1);
  const sourceStart = start + startMarker.length;
  const end = dart.indexOf("\n''';", sourceStart);
  assert.notEqual(end, -1);
  const actionDart = await readFile(new URL(
    '../../../lib/services/agent/browser/browser_page_action_script.dart',
    import.meta.url), 'utf8');
  const actions = actionDart.split("const browserPageActionSource = r'''\n")[1]
    .split("\n''';")[0];
  return dart.slice(sourceStart, end).replace('// __UBC_ACTION_MODULE__', actions)
    .replace('__UBC_AGENT_KEY__', JSON.stringify(agentName));
}

export class DriverClient {
  constructor({ authorize, driver = driverPath, runtime = process.execPath,
    launcher = defaultLauncher, environment } = {}) {
    this.nativeOwner = new NativeOwnerFixture();
    this.ownerAdmitted = false;
    this.cgroupAdmitted = false;
    this.queuedWrites = [];
    this.child = spawn(launcher, [runtime, driver], {
      stdio: ['pipe', 'pipe', 'pipe'],
      env: { ...(environment ?? process.env), ...this.nativeOwner.environment },
    });
    this.child.once('spawn', () => this.nativeOwner.pinChild(this.child.pid));
    this.authorize = authorize;
    this.stdout = '';
    this.stderr = '';
    this.messages = [];
    this.waiters = [];
    this.nextId = 1;
    this.stdoutBuffer = '';
    this.spawnError = null;
    this.failures = new Set();
    // A failed spawn emits 'error' instead of 'exit'. Unhandled it would crash
    // the whole test file; handled, every pending wait fails with its cause.
    this.child.on('error', (error) => {
      this.spawnError = error;
      for (const fail of [...this.failures]) fail();
    });
    this.child.stdout.setEncoding('utf8');
    this.child.stderr.setEncoding('utf8');
    this.child.stdin.on('error', () => {});
    this.child.stdout.on('data', (chunk) => this.#onStdout(chunk));
    this.child.stderr.on('data', (chunk) => {
      this.stderr += chunk;
    });
    this.exit = new Promise((resolve) => {
      this.child.once('exit', (code, signal) => resolve({ code, signal }));
      this.child.once('error', () => resolve({ code: null, signal: null }));
    }).then(async outcome => {
      await this.nativeOwner.cleanup();
      return outcome;
    });
    // Several historical fixtures kill their own helper in t.after. The
    // actual exit listener still joins kernel cleanup; failure makes the test
    // process fail rather than becoming an unobserved promise rejection.
    this.exit.catch(() => {
      process.stderr.write('fixture_native_owner_cleanup_failed\n');
      process.exitCode = 1;
    });
  }

  // The helper only ever writes safe tokens to stderr, so they can go into a
  // failure message; without them a start-up failure is indistinguishable
  // from a hang.
  describe(reason) {
    const details = [];
    if (this.spawnError) details.push(`spawn error: ${this.spawnError.code ?? this.spawnError.message}`);
    const stderr = this.stderr.trim();
    if (stderr) details.push(`helper stderr: ${stderr.split('\n').join(', ')}`);
    return new Error(details.length === 0 ? reason : `${reason} (${details.join('; ')})`);
  }

  #onStdout(chunk) {
    this.stdout += chunk;
    this.stdoutBuffer += chunk;
    while (true) {
      const newline = this.stdoutBuffer.indexOf('\n');
      if (newline === -1) break;
      const line = this.stdoutBuffer.slice(0, newline);
      this.stdoutBuffer = this.stdoutBuffer.slice(newline + 1);
      const message = JSON.parse(line);
      if (message.event === 'owner_ready') {
        try {
          this.nativeOwner.admit(message);
          assert.equal(this.cgroupAdmitted, false);
          this.cgroupAdmitted = true;
          this.child.stdin.write(`${JSON.stringify(this.nativeOwner.acknowledgment)}\n`);
        } catch {
          this.spawnError = new Error('native owner receipt was refused');
          for (const fail of [...this.failures]) fail();
          // No ACK was published, so the trusted helper cannot start a native
          // browser. Actual child exit still runs the exact kernel cleanup.
          this.child.kill('SIGKILL');
          return;
        }
      }
      if (message.event === 'owner_stage_ready') {
        try {
          assert.equal(this.cgroupAdmitted, true);
          assert.equal(this.ownerAdmitted, false);
          this.nativeOwner.admitStage(message);
          this.ownerAdmitted = true;
          for (const write of this.queuedWrites.splice(0)) this.child.stdin.write(write);
        } catch {
          this.spawnError = new Error('native stage receipt was refused');
          for (const fail of [...this.failures]) fail();
          this.child.kill('SIGKILL');
          return;
        }
      }
      this.messages.push(message);
      for (const waiter of [...this.waiters]) waiter(message);
      if (message.event === 'authorize' && this.authorize) {
        Promise.resolve(this.authorize(message)).then((answer) => {
          if (answer === undefined || answer === null || this.child.stdin.destroyed) return;
          this.write({
            authorization: message.requestId,
            allow: answer.allow,
            ...(answer.reason ? { reason: answer.reason } : {}),
          });
        });
      }
    }
  }

  write(value) {
    this.writeRaw(`${JSON.stringify(value)}\n`);
  }

  writeRaw(value) {
    if (!this.ownerAdmitted) this.queuedWrites.push(value);
    else this.child.stdin.write(value);
  }

  command(method, params = {}, timeoutMs = undefined) {
    const id = this.nextId;
    this.nextId += 1;
    this.write({ id, method, params });
    return this.waitFor((message) => message.id === id, timeoutMs);
  }

  waitFor(predicate, timeoutMs = 20_000) {
    const existing = this.messages.find(predicate);
    if (existing) return Promise.resolve(existing);
    if (this.child.exitCode !== null || this.spawnError) {
      return Promise.reject(this.describe('helper exited before the expected protocol message'));
    }
    return new Promise((resolve, reject) => {
      const cleanup = () => {
        clearTimeout(timeout);
        this.waiters = this.waiters.filter((candidate) => candidate !== waiter);
        this.failures.delete(onExit);
        this.child.off('exit', onExit);
      };
      const timeout = setTimeout(() => {
        cleanup();
        reject(this.describe(`bounded test wait expired after ${timeoutMs}ms`));
      }, timeoutMs);
      const waiter = (message) => {
        if (!predicate(message)) return;
        cleanup();
        resolve(message);
      };
      const onExit = () => {
        cleanup();
        reject(this.describe('helper exited before the expected protocol message'));
      };
      this.waiters.push(waiter);
      this.failures.add(onExit);
      this.child.once('exit', onExit);
    });
  }

  async initialize({ executable = '/snap/bin/chromium', bridgeName = '__ubcAgent_test',
    agentName, persistent = false, profileDir } = {}) {
    const bridgeSource = await loadAppBridge(bridgeName);
    const agentSource = agentName ? await loadPageAgent(agentName) : undefined;
    return this.command('initialize', {
      browserExecutable: executable,
      bridgeName,
      bridgeSource,
      ...(agentName ? {agentName, agentSource} : {}),
      ...(persistent ? {persistent, profileDir} : {}),
      width: 1280,
      height: 2200,
    }, INITIALIZE_TIMEOUT_MS);
  }

  // Starts the engine and fails with the helper's own verdict and diagnostic
  // when it does not become ready, instead of `undefined !== { ready: true }`.
  async start(options = {}) {
    const response = await this.initialize(options);
    if (response.result?.ready !== true) {
      // stdout and stderr are independent pipes. Join the failed helper and
      // both pipe closures before constructing its diagnostic; receipt order
      // cannot prove that an earlier stderr write has already reached us.
      const closed = new Promise(resolve => this.child.once('close',resolve));
      this.child.stdin.end();
      await withDeadline(Promise.all([this.exit,closed]),5000);
      throw this.describe(`helper did not become ready: ${JSON.stringify(response.error ?? response.result)}`);
    }
    return response;
  }

  async close() {
    if (this.child.exitCode !== null || this.child.killed) {
      await withDeadline(this.exit, 5000);
      return;
    }
    const response = await this.command('close', {});
    assert.deepEqual(response.result, { closed: true });
    const outcome = await withDeadline(this.exit, 5_000);
    assert.equal(outcome.code, 0);
  }
}

export function withDeadline(promise, timeoutMs) {
  let timer;
  return Promise.race([
    promise,
    new Promise((_, reject) => {
      timer = setTimeout(() => reject(new Error('bounded test deadline expired')), timeoutMs);
    }),
  ]).finally(() => clearTimeout(timer));
}

export async function processDescendants(rootPid) {
  const found = new Set();
  let frontier = [rootPid];
  while (frontier.length > 0) {
    const parent = frontier.shift();
    let contents;
    try {
      contents = await readFile(`/proc/${parent}/task/${parent}/children`, 'utf8');
    } catch {
      continue;
    }
    for (const token of contents.trim().split(/\s+/)) {
      if (!token) continue;
      const pid = Number(token);
      if (!Number.isSafeInteger(pid) || found.has(pid)) continue;
      found.add(pid);
      frontier.push(pid);
    }
  }
  return [...found];
}

export async function waitForProcessesGone(pids, timeoutMs = 4_000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const alive = [];
    for (const pid of pids) {
      try {
        await access(`/proc/${pid}`);
        alive.push(pid);
      } catch {
        // Gone is the expected state.
      }
    }
    if (alive.length === 0) return;
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  assert.fail('browser child process survived helper cleanup');
}
