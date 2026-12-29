// SPDX-License-Identifier: MIT
import { dirname } from 'node:path';
import { hermesStatePath, type HermesStateConfig } from './hermes-title-sync';
import { hermesHelperCommand } from './hermes-credentials-runtime';

/** Only stock configuration APIs run here. No Hermes source or runtime hooks. */
export const homeTargetConfiguration = String.raw`
def reconcile_home_target(chat_id):
    import os
    from hermes_cli.config import load_config, save_config, load_env, read_raw_config_readonly
    env = load_env()
    config = load_config()
    platforms = config.setdefault('platforms', {})
    relay = platforms.setdefault('relay', {})
    # A user-selected relay home (including an env override) is authoritative.
    # Other platforms and their home/thread/provenance fields stay untouched.
    if (env.get('RELAY_HOME_CHANNEL') or os.environ.get('RELAY_HOME_CHANNEL', '')).strip() or relay.get('home_channel'):
        return 'preserved'
    relay['home_channel'] = {'platform': 'relay', 'chat_id': chat_id, 'name': 'UnboundChat'}
    save_config(config)
    saved = read_raw_config_readonly() or {}
    if saved.get('platforms', {}).get('relay', {}).get('home_channel') != relay['home_channel']:
        raise RuntimeError('home_target_unconfirmed')
    return 'configured'
`;
const helper = homeTargetConfiguration + String.raw`
import sys, json, contextlib, logging
logging.disable(logging.CRITICAL)
request = json.loads(sys.stdin.readline(4096))
with contextlib.redirect_stdout(sys.stderr):
    result = reconcile_home_target(request['chat_id'])
print(json.dumps({'state': result}))
`;

export interface HomeTargetOptions {
  readonly home?: HermesStateConfig;
  readonly env?: NodeJS.ProcessEnv;
  readonly timeoutMs?: number;
  readonly command?: typeof hermesHelperCommand;
}

/** Reconcile on connector boot and enrollment: existing bindings need no new
 * pairing. A live gateway adopts the persisted value on its next restart; the
 * app's exact notice filter covers its already-loaded config in the meantime.
 */
export async function reconcileHermesHomeTarget(binary: string | null, profile: string, chatId: string,
  log: (code: string) => void, options: HomeTargetOptions = {}): Promise<void> {
  log('hermes_home_target_started');
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), options.timeoutMs ?? 12000);
  let child: Bun.Subprocess<'pipe', 'pipe', 'ignore'> | undefined;
  try {
    if (!binary) throw Error('hermes_unavailable');
    const statePath = hermesStatePath(profile, options.home);
    if (!statePath) throw Error('profile_invalid');
    const env = { ...(options.env ?? process.env), HERMES_HOME: dirname(statePath), PYTHONUNBUFFERED: '1' };
    const command = await (options.command ?? hermesHelperCommand)(binary, helper, env, controller.signal);
    controller.signal.throwIfAborted();
    child = Bun.spawn(command, { env, signal: controller.signal, killSignal: 'SIGKILL', stdin: 'pipe', stdout: 'pipe', stderr: 'ignore' });
    child.stdin.write(JSON.stringify({ chat_id: chatId }) + '\n');
    child.stdin.end();
    const reader = child.stdout.getReader(); let output = '';
    try {
      for (;;) {
        const part = await reader.read(); if (part.done) break;
        output += new TextDecoder().decode(part.value);
        if (output.length > 256) throw Error('output_invalid');
      }
    } finally { reader.releaseLock(); }
    if (await child.exited !== 0) throw Error('configuration_failed');
    const result = JSON.parse(output);
    if (result.state !== 'preserved' && result.state !== 'configured') throw Error('output_invalid');
    log(result.state === 'preserved' ? 'hermes_home_target_preserved' : 'hermes_home_target_configured');
    log('hermes_home_target_ok');
  } catch (error) {
    // Fixed codes only: upstream exceptions/output can include config secrets.
    log(controller.signal.aborted ? 'hermes_home_target_timed_out' : 'hermes_home_target_failed');
    log('hermes_home_target_error_type_exception');
  } finally {
    clearTimeout(timer);
    if (child) { child.kill('SIGKILL'); await child.exited; }
  }
}
