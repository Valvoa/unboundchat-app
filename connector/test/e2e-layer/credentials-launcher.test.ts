// SPDX-License-Identifier: MIT
import { runtimeStateWriter } from '../helpers/runtime-state';
import { tmpdir } from 'node:os';
import { stockHermesEntryPoint, stockHermesTest } from '../helpers/stock-hermes';
import { afterEach, expect, test } from 'bun:test';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { kill } from 'node:process';
import { HermesCredentialsProcess } from '../../src/core/hermes-credentials-process';

const roots: string[] = [];
const servers: ReturnType<typeof Bun.serve>[] = [];
afterEach(async () => {
  for (const server of servers.splice(0)) await server.stop(true);
  for (const root of roots.splice(0)) rmSync(root, { recursive: true, force: true });
});
function installedLauncher(mode = 'ok', extra = '', handshake = false) {
  let discoveryStarted!: () => void, helperStarted!: () => void, releaseDiscovery!: () => void;
  const discovery = new Promise<void>(resolve => { discoveryStarted = resolve; });
  const helper = new Promise<void>(resolve => { helperStarted = resolve; });
  const released = new Promise<void>(resolve => { releaseDiscovery = resolve; });
  // An awaited HTTP response is a process barrier. Filesystem watchers may
  // coalesce or drop events while the full suite is opening/closing handles.
  const server = handshake ? Bun.serve({ hostname: '127.0.0.1', port: 0, async fetch(request) {
    if (new URL(request.url).pathname === '/discovery') {
      discoveryStarted();
      if (mode === 'held') await released;
    } else helperStarted();
    return new Response(null, { status: 204 });
  } }) : undefined;
  if (server) servers.push(server);
  const signal = (stage: string) => server ? `import http.client\nconnection = http.client.HTTPConnection('127.0.0.1', ${server.port})\nconnection.request('POST', '/${stage}')\nconnection.getresponse().read()\nconnection.close()\n` : '';

  const root = mkdtempSync(join(tmpdir(), 'connector-launcher-')); roots.push(root);
  const modules = join(root, 'managed modules'); mkdirSync(modules);
  // Stock source installs publish a shell launcher and a generation bootstrap.
  // There is deliberately no adjacent Python and no ambient PYTHONPATH.
  writeFileSync(join(modules, 'hermes_bootstrap.py'), readFileSync(new URL('../fixtures/fake-hermes-api.py', import.meta.url), 'utf8') + '\n' + extra);
  const launcher = join(root, 'hermes');
  const resolver = `import json,sys,time,os\nfrom pathlib import Path\n${runtimeStateWriter}\nwrite_runtime_state(Path(${JSON.stringify(join(root, 'discovery.pid'))}), os.getpid())\n${signal('discovery')}\nif ${JSON.stringify(mode)} == 'timeout': time.sleep(60)\nif ${JSON.stringify(mode)} == 'private': print('PRIVATE-OUTPUT-CANARY'); sys.exit(1)\nmodule=sys.argv[sys.argv.index('--module')+1]\nbootstrap="import os,sys,runpy; sys.path.insert(0,"+repr(${JSON.stringify(modules)})+"); import hermes_bootstrap; runpy.run_module("+repr(module)+",run_name='__main__',alter_sys=True)"\nprint(json.dumps(['/usr/bin/python3','-I','-c',bootstrap]))\n`;
  // shlex.join's quoting, including spaces in the installation path.
  const quote = (s: string) => "'" + s.replaceAll("'", "'\"'\"'") + "'";
  writeFileSync(launcher, '#!/bin/sh\nexec /usr/bin/python3 -I -c ' + quote(resolver) + ' "$@"\n', { mode: 0o700 });
  const env = { PATH: '/usr/bin:/bin', HOME: root, HERMES_HOME: join(root, 'data') };
  return { root, launcher, env, discovery, helper, releaseDiscovery, signal };
}

test('stock shell launcher discovers and boots its own Python dependencies for credentials', async () => {
  const f = installedLauncher();
  writeFileSync(join(f.root, 'python3'), '#!/bin/sh\nexit 99\n', { mode: 0o700 });
  const codes: string[] = [];
  const runner = new HermesCredentialsProcess('marko-agent', { hermes: f.launcher, env: f.env, log: code => codes.push(code) });
  const status = await runner.status();
  // The shared stock API double starts with a Gemini default.
  expect(status).toEqual({ command: 'status', providers: [], default_provider: 'gemini', default_model: 'gemini-test', credential_revision: expect.stringMatching(/^[a-f0-9]{64}$/) });
  expect((await runner.providers()).some(p => p.provider === 'openrouter')).toBe(true);
  expect(runner.env.HERMES_HOME).toBe(join(f.root, 'data/profiles/marko-agent'));
  expect(codes).toContain('credentials_runtime_managed');
});

test('failed runtime discovery returns a fixed code and hides upstream output', async () => {
  const f = installedLauncher('private');
  const runner = new HermesCredentialsProcess('default', { hermes: f.launcher, env: f.env });
  await expect(runner.status()).rejects.toThrow('credentials_runtime_unavailable');
});

test('runtime discovery and helper share the command time budget', async () => {
  const f = installedLauncher('timeout', '', true);
  let expire!: () => void, cancelled = false;
  const runner = new HermesCredentialsProcess('default', { hermes: f.launcher, env: f.env, commandTimeoutMs: 100,
    scheduleTimeout: (callback, ms) => { expect(ms).toBe(100); expire = callback; return () => { cancelled = true; }; } });
  const result = runner.status().then(() => null, error => error);
  try {
    await f.discovery; expire();
    expect((await result)?.message).toBe('credentials_timed_out');
    expect(cancelled).toBe(true);
  } finally { expire(); await result; }
});

for (const stage of ['discovery', 'helper'] as const) {
  test(`key-write deadline includes cold ${stage} but still kills and joins a stalled child`, async () => {
    const f = installedLauncher(stage === 'discovery' ? 'timeout' : 'ok', '', true);
    let expire!: () => void, deadline = 0, now = 0, cancelled = false, settled = false;
    const codes: string[] = [];
    const runner = new HermesCredentialsProcess('default', { hermes: f.launcher, env: f.env,
      scheduleTimeout: (callback, ms) => { deadline = ms; expire = callback; return () => { cancelled = true; }; },
      helper: `import os,sys,time,json\nfrom pathlib import Path\n${runtimeStateWriter}\nwrite_runtime_state(Path(${JSON.stringify(join(f.root, 'helper.pid'))}), os.getpid())\n${f.signal('helper')}time.sleep(60)`,
      log: (code, count) => codes.push(code + ':' + (count ?? 0)),
    });
    const result = runner.setKey({ command: 'set_api_key', provider: 'openrouter', key: 'PRIVATE-KEY-CANARY', makeDefault: false })
      .then(() => { settled = true; return null; }, error => { settled = true; return error; });
    try {
      await (stage === 'discovery' ? f.discovery : f.helper);
      expect(deadline).toBe(30_000);
      now += 12_000;
      if (now >= deadline) expire();
      await Promise.resolve();
      expect(settled).toBe(false);
      expect(cancelled).toBe(false);
      now += 18_000;
      if (now >= deadline) expire();
      expect((await result)?.message).toBe('credentials_timed_out');
      expect(cancelled).toBe(true);
    } finally { expire(); await result; }
    const pidFile = stage === 'discovery' ? 'discovery.pid' : 'helper.pid';
    expect(() => kill(Number(readFileSync(join(f.root, pidFile), 'utf8')), 0)).toThrow();
    expect(codes).toContain('credentials_command_budget_ms:30000');
    expect(codes.some(code => code.startsWith('credentials_command_duration_ms:'))).toBe(true);
    expect(codes.join()).not.toContain('PRIVATE');
  });
}

for (const stage of ['discovery', 'helper'] as const) {
  test(`close cancels and joins credential ${stage} before its timeout`, async () => {
    const f = installedLauncher(stage === 'discovery' ? 'timeout' : 'ok', '', true);
    const codes: string[] = [];
    const runner = new HermesCredentialsProcess('default', { hermes: f.launcher, env: f.env,
      helper: `import os,sys,time,json\nfrom pathlib import Path\n${runtimeStateWriter}\nwrite_runtime_state(Path(${JSON.stringify(join(f.root, 'helper.pid'))}), os.getpid())\n${f.signal('helper')}time.sleep(60)`,
      log: (code, count) => codes.push(code + ':' + (count ?? 0)),
    });
    const outcome = runner.recover().then(() => null, error => error);
    try {
      await (stage === 'discovery' ? f.discovery : f.helper);
      const closing = runner.close();
      expect(runner.close()).toBe(closing);
      await closing;
      expect((await outcome)?.message).toBe('credentials_cancelled');
    } finally { await runner.close(); await outcome; }
    const files = stage === 'discovery' ? ['discovery.pid'] : ['discovery.pid', 'helper.pid'];
    for (const file of files) expect(() => kill(Number(readFileSync(join(f.root, file), 'utf8')), 0)).toThrow();
    expect(codes).toContain('credentials_process_shutdown_started:1');
    expect(codes).toContain('credentials_command_cancelled:0');
    expect(codes).toContain('credentials_pool_recovery_cancelled:0');
    expect(codes).toContain('credentials_error_type_exception:0');
    expect(codes).toContain('credentials_cancelled:0');
    expect(codes.some(code => code.startsWith('credentials_process_shutdown_ok:'))).toBe(true);
    await expect(runner.providers()).rejects.toThrow('credentials_cancelled');
  });
}

test('close fences discovery that has not started yet', async () => {
  const f = installedLauncher();
  const runner = new HermesCredentialsProcess('default', { hermes: f.launcher, env: f.env });
  const outcome = runner.status().then(() => null, error => error);
  await runner.close();
  expect((await outcome)?.message).toBe('credentials_cancelled');
  expect(existsSync(join(f.root, 'discovery.pid'))).toBe(false);
});

for (const command of ['remove'] as const) {
  test(`close cancels and joins stock ${command} CLI work without starting another command`, async () => {
    const f = installedLauncher('ok', '', true);
    writeFileSync(f.launcher, `#!/usr/bin/python3\nimport os,sys,time,json\nfrom pathlib import Path\n${runtimeStateWriter}\nwrite_runtime_state(Path(${JSON.stringify(join(f.root, 'cli.pid'))}), os.getpid())\nPath(${JSON.stringify(join(f.root, 'cli-args.json'))}).write_text(json.dumps(sys.argv[1:]))\n${f.signal('helper')}time.sleep(60)`, { mode: 0o700 });
    const codes: string[] = [];
    const runner = new HermesCredentialsProcess('default', { hermes: f.launcher, env: f.env, log: code => codes.push(code) });
    const outcome = runner.remove('zai')
      .then(() => null, error => error);
    try {
      await f.helper;
      await runner.close();
      expect((await outcome)?.message).toBe('credentials_cancelled');
    } finally { await runner.close(); await outcome; }
    expect(() => kill(Number(readFileSync(join(f.root, 'cli.pid'), 'utf8')), 0)).toThrow();
    expect(JSON.parse(readFileSync(join(f.root, 'cli-args.json'), 'utf8'))).toEqual(['--profile', 'default', 'auth', 'logout', 'zai']);
    expect(codes).toContain('credentials_command_cancelled');
    expect(codes).toContain('credentials_process_shutdown_ok');
    await expect(runner.remove('zai')).rejects.toThrow('credentials_cancelled');
  });
}


stockHermesTest('real stock provider catalog fits the credential wire and keeps the canonical router', async ({ python, upstream }) => {
  const root = mkdtempSync(join(tmpdir(), 'connector-launcher-')); roots.push(root);
  const codes: string[] = [];
  const runner = new HermesCredentialsProcess('default', { hermes: stockHermesEntryPoint(root, python), python,
    env: { PATH: Bun.env.PATH, HOME: root, HERMES_HOME: root, PYTHONPATH: upstream, PYTHONDONTWRITEBYTECODE: '1' },
    log: code => codes.push(code),
  });
  const providers = await runner.providers();
  expect(providers.some(p => p.provider === 'openrouter')).toBe(true);
  expect(providers.some(p => p.provider === 'router')).toBe(true);
  expect(providers.some(p => p.provider === 'router.com')).toBe(false);
  expect(codes).toContain('credentials_provider_alias_unsupported');
});


test('managed restart worker keeps the installation bootstrap instead of bare sys.executable', async () => {
  const f = installedLauncher('ok', runtimeStateWriter + String.raw`
auth.__file__ = str(Path(__file__).parent / 'hermes_cli' / 'auth.py')
gateway_cli._installed_service_kind = lambda: 'systemd'
def service_call(kind, verb, system):
    home = Path(os.environ['HERMES_HOME'])
    (home / 'service.json').write_text(json.dumps([kind, verb, system]))
    write_runtime_state(home / 'restart.json', {'pid': os.getpid(), 'gateway_state': 'running'})
gateway_cli._service_call = service_call
launchers = types.ModuleType('hermes_cli._launchers')
def runtime_command(root, args, code):
    home = Path(os.environ['HERMES_HOME'])
    home.mkdir(parents=True, exist_ok=True)
    (home / 'worker-bootstrap.json').write_text(json.dumps({'root': str(root), 'bound': True}))
    bootstrap = 'import sys; sys.path.insert(0, ' + repr(str(Path(__file__).parent)) + '); import hermes_bootstrap\n'
    return [sys.executable, '-I', '-c', bootstrap + code, *args]
launchers.runtime_command = runtime_command
sys.modules[launchers.__name__] = launchers
`);
  const runner = new HermesCredentialsProcess('default', { hermes: f.launcher, env: f.env, readinessTimeoutMs: 1500 });
  await runner.prepareRestart(); await runner.restart();
  expect(JSON.parse(readFileSync(join(f.env.HERMES_HOME, 'worker-bootstrap.json'), 'utf8')).bound).toBe(true);
  expect(JSON.parse(readFileSync(join(f.env.HERMES_HOME, 'service.json'), 'utf8'))).toEqual(['systemd', 'restart', false]);
});


test('legacy env-Python console scripts keep their adjacent interpreter contract', async () => {
  const f = installedLauncher();
  const { symlinkSync } = await import('node:fs');
  symlinkSync('/usr/bin/python3', join(f.root, 'python3'));
  writeFileSync(f.launcher, '#!/usr/bin/env python3\n', { mode: 0o700 });
  const codes: string[] = [];
  const runner = new HermesCredentialsProcess('default', { hermes: f.launcher, env: f.env, log: code => codes.push(code),
    helper: "import sys,json; sys.stdin.readline(); print(json.dumps({'command':'status','providers':[],'default_provider':None,'default_model':None}))", });
  expect((await runner.status()).command).toBe('status');
  expect(codes).toContain('credentials_runtime_legacy');
});

for (const stage of ['discovery', 'helper', 'shared'] as const) {
  test(`launcher ${stage} timeout joins children and hides private output`, async () => {
    const f = installedLauncher(stage === 'discovery' ? 'timeout' : stage === 'shared' ? 'held' : 'ok', '', true);
    const codes: string[] = [];
    let expire: (() => void) | undefined, cancelled = false;
    const budgets: number[] = [];
    let now = 0, deadline = 0;
    const advance = (ms: number) => { now += ms; if (now >= deadline) expire!(); };
    const runner = new HermesCredentialsProcess('default', {
      hermes: f.launcher, env: f.env, commandTimeoutMs: 600,
      scheduleTimeout: (callback, ms) => { budgets.push(ms); deadline = now + ms; expire = callback; return () => { cancelled = true; }; },
      helper: `import os,sys,time,json\nfrom pathlib import Path\n${runtimeStateWriter}\nwrite_runtime_state(Path(${JSON.stringify(join(f.root, 'helper.pid'))}), os.getpid())\n${f.signal('helper')}print('PRIVATE-STDERR-CANARY',file=sys.stderr,flush=True)\ntime.sleep(60)`,
      log: (code, count) => codes.push(code + ':' + (count ?? 0)),
    });
    const result = runner.status();
    // Keep the rejection observed while waiting for a child-start signal.
    const outcome = result.then(() => null, error => error);
    try {
      expect(budgets).toEqual([600]);
      await f.discovery;
      if (stage === 'shared') { advance(350); f.releaseDiscovery(); }
      if (stage !== 'discovery') await f.helper;
      expect(budgets).toEqual([600]);
      expect(deadline).toBe(600);
      expect(cancelled).toBe(false);
      advance(stage === 'shared' ? 250 : 600);
      expect((await outcome)?.message).toBe('credentials_timed_out');
      expect(cancelled).toBe(true);
    } finally { expire?.(); await outcome; f.releaseDiscovery(); }
    for (const filename of stage === 'discovery' ? ['discovery.pid'] : ['discovery.pid', 'helper.pid']) {
      const pid = Number(readFileSync(join(f.root, filename), 'utf8'));
      expect(() => kill(pid, 0)).toThrow();
    }
    expect(codes.join()).not.toContain('PRIVATE');
    expect(codes).toContain('credentials_command_budget_ms:600');
    expect(codes.some(code => code.startsWith('credentials_discovery_duration_ms:'))).toBe(true);
    expect(codes.some(code => code.startsWith('credentials_command_duration_ms:'))).toBe(true);
    if (stage !== 'discovery') expect(codes.some(code => code.startsWith('credentials_helper_duration_ms:'))).toBe(true);
  });
}

test('cancellation diagnostics commit together after the helper actually exits', async () => {
  const f = installedLauncher('ok', '', true);
  const batches: ReadonlyArray<readonly [string, number?]>[] = [];
  let aliveWhenCancelled: boolean | undefined;
  const record = (code: string) => {
    if (code !== 'credentials_command_cancelled') return;
    const pid = Number(readFileSync(join(f.root, 'helper.pid'), 'utf8'));
    try { kill(pid, 0); aliveWhenCancelled = true; }
    catch (error) {
      if ((error as NodeJS.ErrnoException).code !== 'ESRCH') throw error;
      aliveWhenCancelled = false;
    }
  };
  const runner = new HermesCredentialsProcess('default', { hermes: f.launcher, env: f.env,
    helper: `import os,time\nfrom pathlib import Path\nPath(${JSON.stringify(join(f.root, 'helper.pid'))}).write_text(str(os.getpid()))\n${f.signal('helper')}time.sleep(60)`,
    log: record,
    logBatch: events => { batches.push(events); for (const [code] of events) record(code); },
  });
  const outcome = runner.status().then(() => null, error => error);
  try {
    await f.helper;
    await runner.close();
    expect((await outcome)?.message).toBe('credentials_cancelled');
    expect(aliveWhenCancelled).toBe(false);
    const cancellation = batches.filter(events => events.some(([code]) => code === 'credentials_command_cancelled'));
    expect(cancellation).toHaveLength(1);
    expect(cancellation[0]!.map(([code]) => code)).toEqual([
      'credentials_command_cancelled', 'credentials_helper_duration_ms', 'credentials_command_duration_ms',
    ]);
  } finally { await runner.close(); await outcome; }
});

test('shutdown joins its helper even when the start diagnostic cannot persist', async () => {
  const f = installedLauncher('ok', '', true);
  let settled = false;
  const runner = new HermesCredentialsProcess('default', { hermes: f.launcher, env: f.env,
    helper: `import os,time\nfrom pathlib import Path\nPath(${JSON.stringify(join(f.root, 'helper.pid'))}).write_text(str(os.getpid()))\n${f.signal('helper')}time.sleep(60)`,
    log: code => { if (code === 'credentials_process_shutdown_started') throw Error('synthetic_log_failure'); },
  });
  const outcome = runner.status().then(() => { settled = true; return null; }, error => { settled = true; return error; });
  try {
    await f.helper;
    await expect(runner.close()).rejects.toThrow('synthetic_log_failure');
    expect(settled).toBe(true);
    expect((await outcome)?.message).toBe('credentials_cancelled');
    expect(() => kill(Number(readFileSync(join(f.root, 'helper.pid'), 'utf8')), 0)).toThrow();
  } finally { await runner.close().catch(() => undefined); await outcome; }
});


test('shutdown commits its adjacent lifecycle diagnostics together', async () => {
  const batches: ReadonlyArray<readonly [string, number?]>[] = [];
  const singles: string[] = [];
  const runner = new HermesCredentialsProcess('default', {
    log: code => singles.push(code),
    logBatch: events => batches.push(events),
  });
  await runner.close();
  expect(singles).toEqual([]);
  expect(batches.map(events => events.map(([code]) => code))).toEqual([[
    'credentials_process_shutdown_started', 'credentials_process_shutdown_ok',
  ]]);
  expect(batches[0]![0]![1]).toBe(0);
});
