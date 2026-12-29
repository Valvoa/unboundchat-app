// SPDX-License-Identifier: MIT
import { accessSync, constants, lstatSync, realpathSync, statSync } from 'node:fs';
import { homedir } from 'node:os';
import { delimiter, join, resolve } from 'node:path';

export const HERMES_NOT_FOUND = 'Hermes not found on the service PATH or in ~/.local/bin';
export interface HermesBinaryOptions {
  env?: NodeJS.ProcessEnv;
  home?: string | undefined;
  uid?: number;
  /** Explicit installation/test override still passes the same safety checks. */
  binary?: string | undefined;
  which?: ((name: string) => string | null) | undefined;
  systemPath?: string;
  log?: ((code: string) => void) | undefined;
}

/** Resolve once per operation, using the service environment rather than a login
 * shell. Never run a writable or foreign-owned executable from an earlier PATH.
 */
export function resolveHermesBinary(options: HermesBinaryOptions = {}): string | null {
  const env = options.env ?? process.env, uid = options.uid ?? process.getuid?.();
  const home = options.home ?? (env.HOME || homedir());
  const paths = options.binary ? [options.binary] : [
    ...(options.which ? [options.which('hermes')].filter((p): p is string => !!p) :
      (env.PATH ?? '').split(delimiter).map(p => join(p || '.', 'hermes'))),
    join(home, '.local/bin/hermes'), options.systemPath ?? '/usr/local/bin/hermes',
  ];
  for (const candidate of new Set(paths)) {
    try {
      const link = lstatSync(candidate), target = statSync(candidate);
      if (![0, uid].includes(link.uid) || ![0, uid].includes(target.uid)) {
        options.log?.('hermes_binary_rejected_owner'); continue;
      }
      if (!target.isFile()) { options.log?.('hermes_binary_rejected_not_file'); continue; }
      if (target.mode & 0o022) { options.log?.('hermes_binary_rejected_writable'); continue; }
      if (!(target.mode & 0o111)) { options.log?.('hermes_binary_rejected_not_executable'); continue; }
      accessSync(candidate, constants.X_OK);
      return resolve(realpathSync(candidate));
    } catch (error) {
      const code = (error as NodeJS.ErrnoException).code;
      if (code !== 'ENOENT' && code !== 'ENOTDIR') options.log?.(code === 'EACCES' || code === 'EPERM' ? 'hermes_binary_rejected_not_executable' : 'hermes_binary_inspection_failed');
    }
  }
  return null;
}
