// SPDX-License-Identifier: MIT
import { homedir } from 'node:os';
import { basename, dirname, join, parse, sep } from 'node:path';

// Like pathlib.Path: remove redundant separators and ".", but retain "..".
// Resolving it lexically could change which DB a symlinked custom home names.
function lexicalPath(value: string): string {
  const path = process.platform === 'win32' ? value.replaceAll('/', sep) : value;
  const root = parse(path).root;
  const prefix = sep === '/' && path.startsWith('//') && !path.startsWith('///') ? '//' : root;
  return prefix + path.slice(root.length).split(sep).filter(p => p && p !== '.').join(sep) || '.';
}

function childPath(home: string, ...parts: string[]): string {
  if (home === '.') return parts.join(sep);
  const separator = home.endsWith(sep) || process.platform === 'win32' && /^[A-Za-z]:$/.test(home) ? '' : sep;
  return home + separator + parts.join(sep);
}

/** Stock hermes_cli.profiles.resolve_profile_env launch-path rules.
 * Keep an explicit HERMES_HOME, including a custom home under ~/.hermes.
 * Only profile_root_for_env_home's terminal profiles/<name> is stripped.
 * Never use get_default_hermes_root's broader native-home containment rule.
 */
export function hermesProfileHome(profile: string, env: NodeJS.ProcessEnv = process.env, userHome = homedir()): string {
  const name = profile.trim().toLowerCase();
  if (!/^[a-z0-9][a-z0-9_-]{0,63}$/.test(name) || ['hermes', 'test', 'tmp', 'root', 'sudo'].includes(name)) throw Error('history_profile_invalid');
  const suffix = env.HERMES_DATA_DIR_SUFFIX ?? '';
  const native = process.platform === 'win32'
    ? join(env.LOCALAPPDATA?.trim() || join(userHome, 'AppData', 'Local'), 'hermes' + suffix)
    : join(userHome, '.hermes' + suffix);
  let root = lexicalPath(env.HERMES_HOME?.trim() || native);
  if (basename(dirname(root)) === 'profiles') root = dirname(dirname(root));
  return name === 'default' ? root : childPath(root, 'profiles', name);
}

/** Shared state.db path for connector readers; opening remains read-only. */
export function hermesStatePath(profile: string, env: NodeJS.ProcessEnv = process.env, userHome = homedir()): string {
  return childPath(hermesProfileHome(profile, env, userHome), 'state.db');
}
