// SPDX-License-Identifier: MIT
import { afterEach, expect, test } from 'bun:test';
import { mkdtempSync, readFileSync, writeFileSync, rmSync, existsSync } from 'node:fs';
import { join } from 'node:path';
import { HermesCredentialsProcess } from '../../src/core/hermes-credentials-process';
import { credentialsHelper } from '../../src/core/hermes-credentials-helper';
import { stockHermesEntryPoint, stockHermesTest } from '../helpers/stock-hermes';
import { fileCondition } from '../helpers/file-condition';

// Bun timeouts do not unwind a pending test body. Hooks own held commands and
// the independent gateway writer even when an awaited helper never replies.
const heldCommands = new Set<HermesCredentialsProcess>();
const fixtureCleanups = new Set<() => Promise<void>>();
function heldRunner(options: ConstructorParameters<typeof HermesCredentialsProcess>[1]) {
  const runner = new HermesCredentialsProcess('default', { ...options, scheduleTimeout: () => () => {} });
  heldCommands.add(runner);
  return runner;
}
async function cleanupHeldFixtures() {
  await Promise.all([...heldCommands].map(runner => runner.close()));
  heldCommands.clear();
  for (const cleanup of fixtureCleanups) { await cleanup(); fixtureCleanups.delete(cleanup); }
}
afterEach(cleanupHeldFixtures, 120_000);

test('held command cleanup hook joins a helper that never closes stdout', async () => {
  const home = mkdtempSync(join(import.meta.dir, '.held-helper-'));
  const binary = join(home, 'hermes');
  const pidFile = join(home, 'helper.pid');
  writeFileSync(binary, '#!/usr/bin/python3\n', { mode: 0o700 });
  const runner = heldRunner({ hermes: binary, python: '/usr/bin/python3', env: { HERMES_HOME: home },
    helper: `import os, signal\nfrom pathlib import Path\nPath(${JSON.stringify(pidFile)}).write_text(str(os.getpid()))\nwhile True: signal.pause()\n` });
  let outcome: Promise<unknown> | undefined;
  try {
    outcome = runner.setKey({ command: 'set_api_key', provider: 'openrouter', key: 'SYNTHETIC', makeDefault: false }).catch(error => error);
    await fileCondition(home, () => existsSync(pidFile) && Number(readFileSync(pidFile, 'utf8')) > 0);
    const pid = Number(readFileSync(pidFile, 'utf8'));
    expect(() => process.kill(pid, 0)).not.toThrow();
    // Invoke exactly the registered hook during a pending read. No command
    // deadline or deliberately failing Bun test decides the outcome.
    await cleanupHeldFixtures();
    expect(() => process.kill(pid, 0)).toThrow();
    expect(await outcome).toMatchObject({ message: 'credentials_cancelled' });
  } finally {
    // The red run must not leak its fixture either.
    await runner.close(); await outcome;
    rmSync(home, { recursive: true, force: true });
  }
}, 120_000);

for (const native of [false, true]) stockHermesTest(`stock ${native ? 'v0.22.5' : 'v0.22.2'} live gateway pool writer cannot resurrect superseded credentials`, async ({ python, upstream }) => {
  const home = mkdtempSync(join(import.meta.dir, '.live-pool-'));
  const writer = new URL('../fixtures/stock-credential-writer.py', import.meta.url).pathname;
  const env = { PATH: Bun.env.PATH, HOME: home, HERMES_HOME: home, PYTHONPATH: home + ':' + upstream, PYTHONDONTWRITEBYTECODE: '1', TEST_POOL_WRITER: writer };
  // Patch the supervisor boundary in every helper/worker process. No system
  // service, production home or stock source file is touched.
  writeFileSync(join(home, 'sitecustomize.py'), `
import os, json, time, signal, subprocess, sys
from pathlib import Path
from hermes_cli import gateway
from gateway import status
home = Path(os.environ['HERMES_HOME'])
def state():
    try: return json.loads((home/'writer.json').read_text())
    except FileNotFoundError: return {}
status.get_running_pid = lambda **kwargs: state().get('pid')
status.read_runtime_status = state
gateway._installed_service_kind = lambda: 'systemd'
def service(kind, verb, system):
    with (home/'lifecycle').open('a') as out: out.write(verb+'\\n')
    if verb in ('stop', 'restart'):
        if (home/'refuse-stop').exists(): return
        pid = state().get('pid')
        if pid:
            os.kill(pid, signal.SIGTERM)
            deadline = time.monotonic()+5
            while state().get('pid') == pid:
                if time.monotonic() > deadline: raise RuntimeError('writer_stop_timeout')
                time.sleep(.02)
    if verb == 'start' and state().get('pid'): return
    if verb in ('start', 'restart'):
        subprocess.Popen([sys.executable, '-u', os.environ['TEST_POOL_WRITER']], stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
gateway._service_call = service
`);
  const codes: string[] = [];
  const helper = `
import httpx
original = httpx.AsyncClient
class LocalClient(original):
    def __init__(self, *args, **kwargs):
        kwargs['transport'] = httpx.MockTransport(lambda request: httpx.Response(200))
        super().__init__(*args, **kwargs)
httpx.AsyncClient = LocalClient
` + credentialsHelper;
  // Stock replies and writer publications decide progress. These assertions
  // concern recovery/persistence; the outer test alone bounds a hung command.
  const runner = heldRunner({ python, hermes: stockHermesEntryPoint(home, python), env, helper, readinessTimeoutMs: 10000, log: code => codes.push(code) });
  const until = (predicate: () => boolean) => fileCondition(home, predicate);
  let child: ReturnType<typeof Bun.spawn> | undefined;
  const rows = () => JSON.parse(readFileSync(join(home, 'auth.json'), 'utf8')).credential_pool.openrouter;
  fixtureCleanups.add(async () => {
    await runner.close();
    const state = join(home, 'writer.json');
    if (existsSync(state)) {
      const pid = JSON.parse(readFileSync(state, 'utf8')).pid;
      process.kill(pid, 'SIGTERM');
      await until(() => !existsSync(state));
    }
    if (child) { child.kill(); await child.exited; }
    rmSync(home, { recursive: true, force: true });
  });
  await runner.setKey({ command: 'set_api_key', provider: 'openrouter', key: 'PRIVATE-OLD', makeDefault: false });
  child = Bun.spawn([python, '-u', writer], { env, stdin: 'ignore', stdout: 'ignore', stderr: 'ignore' });
  await until(() => existsSync(join(home, 'writer.json')));
  const oldPid = JSON.parse(readFileSync(join(home, 'writer.json'), 'utf8')).pid;
  await runner.setKey({ command: 'set_api_key', provider: 'openrouter', key: 'PRIVATE-NEW', makeDefault: false });
  const tick = readFileSync(join(home, 'writer-ticks'), 'utf8');
  await until(() => { const next = readFileSync(join(home, 'writer-ticks'), 'utf8'); return next.length > 0 && next !== tick; });
  expect(rows().filter((r: any) => r.unbound_connector_owned)).toHaveLength(2);
  writeFileSync(join(home, 'refuse-stop'), '1');
  await expect(runner.recover()).rejects.toThrow('credentials_restart_failed');
  await expect(runner.status()).rejects.toThrow('credentials_restart_failed');
  expect(rows().filter((r: any) => r.unbound_connector_owned)).toHaveLength(2);
  expect(codes).toContain('credentials_pool_recovery_failed');
  expect(codes).toContain('credentials_pool_cleanup_failed');
  expect(codes).toContain('credentials_error_type_exception');
  expect(codes).toContain('credentials_restart_failed');
  rmSync(join(home, 'refuse-stop'));
  await runner.prepareRestart(); await runner.restart();
  expect(JSON.parse(readFileSync(join(home, 'writer.json'), 'utf8')).pid).not.toBe(oldPid);
  const restartedTick = readFileSync(join(home, 'writer-ticks'), 'utf8');
  await until(() => { const next = readFileSync(join(home, 'writer-ticks'), 'utf8'); return next.length > 0 && next !== restartedTick; });
  expect(rows().filter((r: any) => r.unbound_connector_owned)).toHaveLength(1);
  expect(rows().find((r: any) => r.unbound_connector_owned).access_token).toBe('PRIVATE-NEW');
  expect(readFileSync(join(home, 'lifecycle'), 'utf8')).toBe('stop\nstart\nstop\nstart\n');
  await runner.recover(); await runner.status();
  expect(rows().filter((r: any) => r.unbound_connector_owned)).toHaveLength(1);
  expect(codes.join()).not.toContain('PRIVATE');
}, 120_000, native);
