// SPDX-License-Identifier: MIT
import { resetPhonePort, stopAndCheckPhones } from './helpers';
import { expect, test } from 'bun:test';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createConnectorCore } from '../../src/core/index';
import { LoopbackDevTransport } from '../../src/core/dev-transport';
import { devToken } from '../../src/shared/security';
import { reconcileHermesHomeTarget } from '../../src/core/hermes-home-target';

// The stock API boundary is doubled here; stock-cron uses the real APIs/runner.
const api = String.raw`
import sys, types, os, json
from pathlib import Path
home = Path(os.environ['HERMES_HOME'])
home.mkdir(parents=True, exist_ok=True)
path = home / 'config.json'
module = types.ModuleType('hermes_cli.config')
module.load_config = lambda: json.loads(path.read_text()) if path.exists() else {}
module.read_raw_config_readonly = module.load_config
module.load_env = lambda: {'RELAY_HOME_CHANNEL': os.environ.get('TEST_RELAY_HOME', '')}
def save(config):
    if os.environ.get('TEST_CONFIG_FAILURE'): raise OSError('PRIVATE_CONFIG_SECRET')
    path.write_text(json.dumps(config))
module.save_config = save
sys.modules['hermes_cli'] = types.ModuleType('hermes_cli')
sys.modules['hermes_cli.config'] = module
`;

for (const existing of [false, true]) test(`profile home configured once; other platforms preserved (existing relay ${existing})`, async () => {
  const root = mkdtempSync(join(import.meta.dir, '.home-'));
  const home = join(root, 'profiles', 'work'); mkdirSync(home, { recursive: true });
  const original = { platforms: { telegram: { home_channel: { chat_id: 'telegram-user-home', thread_id: 'topic' } },
    ...(existing ? { relay: { home_channel: { platform: 'relay', chat_id: 'user-relay-home', thread_id: 'user-thread' } } } : {}) }, model: { default: 'user-model' } };
  writeFileSync(join(home, 'config.json'), JSON.stringify(original));
  const logs: string[] = [];
  const options = { home: { home: root }, command: async (_binary: string, helper: string) => ['/usr/bin/python3', '-u', '-c', api + '\n' + helper] };
  try {
    await reconcileHermesHomeTarget('fixture', 'work', 'connector-root', c => logs.push(c), options);
    const result = JSON.parse(readFileSync(join(home, 'config.json'), 'utf8'));
    expect(result.platforms.telegram).toEqual(original.platforms.telegram);
    expect(result.model).toEqual(original.model);
    expect(result.platforms.relay.home_channel).toEqual(existing ? original.platforms.relay!.home_channel : {
      platform: 'relay', chat_id: 'connector-root', name: 'UnboundChat',
    });
    expect(logs).toContain(existing ? 'hermes_home_target_preserved' : 'hermes_home_target_configured');
    logs.length = 0;
    await reconcileHermesHomeTarget('fixture', 'work', 'different-root', c => logs.push(c), options);
    expect(logs).toEqual(['hermes_home_target_started', 'hermes_home_target_preserved', 'hermes_home_target_ok']);
    expect(JSON.parse(readFileSync(join(home, 'config.json'), 'utf8'))).toEqual(result);
  } finally { rmSync(root, { recursive: true, force: true }); }
});

for (const mode of ['env', 'failure', 'timeout', 'unavailable']) test(`home target ${mode} has content-free diagnostics`, async () => {
  const root = mkdtempSync(join(import.meta.dir, '.home-')), logs: string[] = [];
  try {
    await reconcileHermesHomeTarget(mode === 'unavailable' ? null : 'fixture', 'default', 'PRIVATE_CHAT_SENTINEL', c => logs.push(c), {
      home: { home: root }, timeoutMs: mode === 'timeout' ? 50 : 2000,
      env: { PATH: '/usr/bin:/bin', ...(mode === 'env' ? { TEST_RELAY_HOME: 'user-env-home' } : {}), ...(mode === 'failure' ? { TEST_CONFIG_FAILURE: '1' } : {}) },
      command: async (_binary, helper) => ['/usr/bin/python3', '-u', '-c', mode === 'timeout' ? 'import time; time.sleep(60)' : api + '\n' + helper],
    });
    expect(logs).toContain(mode === 'env' ? 'hermes_home_target_preserved' : mode === 'timeout' ? 'hermes_home_target_timed_out' : 'hermes_home_target_failed');
    if (mode !== 'env') expect(logs).toContain('hermes_home_target_error_type_exception');
    expect(logs.join()).not.toMatch(/PRIVATE_|user-env-home|connector-root/);
  } finally { rmSync(root, { recursive: true, force: true }); }
});


test('enrollment returns before reconciliation; existing binding reconciles at next startup without re-pairing', async () => {
  const root = mkdtempSync(join(import.meta.dir, '.home-'));
  const config = { dataDir: join(root, 'connector'), hermes: { home: join(root, 'hermes') }, listen: { host: '127.0.0.1', port: 0 } };
  const calls: { profile: string; chatId: string }[] = [];
  let release!: () => void;
  const held = new Promise<void>(resolve => { release = resolve; });
  const core = createConnectorCore({
    transport: () => new LoopbackDevTransport(devToken(config.dataDir)),
    async homeTarget(_binary, profile, chatId, log) {
      calls.push({ profile, chatId });
      log('hermes_home_target_started');
      if (calls.length === 1) await held;
      log('hermes_home_target_ok');
    },
  });
  let running: Awaited<ReturnType<typeof core.startConnector>> | undefined;
  try {
    const binding = await core.createBinding(config, 'work');
    running = await core.startConnector(config);
    expect(calls).toHaveLength(0);
    const response = await fetch(running.listenUrl + '/relay/enroll', { method: 'POST',
      body: JSON.stringify({ gatewayId: binding.binding.id, enrollmentToken: binding.enrollmentToken }), signal: AbortSignal.timeout(2000) });
    expect(response.status).toBe(200);
    await response.body?.cancel();
    expect(calls).toHaveLength(1);
    expect(calls[0]!.profile).toBe('work');
    expect(calls[0]!.chatId).toMatch(/^[0-9a-f-]{36}$/);
    release();
    await stopAndCheckPhones(running); running = undefined;
    resetPhonePort(config.dataDir);
    running = await core.startConnector(config);
    expect(calls).toHaveLength(2);
    expect(calls[1]).toEqual(calls[0]);
  } finally { release(); await running?.stop(); rmSync(root, { recursive: true, force: true }); }
});
