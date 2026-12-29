// SPDX-License-Identifier: MIT
import { existsSync, openSync, closeSync, readSync, realpathSync } from 'node:fs';
import { dirname, join } from 'node:path';

/** Stock's machine boundary selects this installation's Python and dependencies.
 * The helper is an in-memory module, so stock source and install files stay intact.
 */
export async function credentialsRuntimeCommand(hermes: string, helper: string, env: NodeJS.ProcessEnv, signal: AbortSignal): Promise<string[]> {
  const child = Bun.spawn([hermes, '--print-runtime-command', '--module', '_unbound_credentials'], {
    env, signal, killSignal: 'SIGKILL', stdin: 'ignore', stdout: 'pipe', stderr: 'ignore',
  });
  const reader = child.stdout.getReader();
  const chunks: Uint8Array[] = []; let bytes = 0;
  try {
    for (;;) {
      const part = await reader.read(); if (part.done) break;
      bytes += part.value.length;
      if (bytes > 65536) throw Error('credentials_runtime_invalid');
      chunks.push(part.value);
    }
    if (await child.exited !== 0) throw Error('credentials_runtime_unavailable');
    let argv: unknown;
    try { argv = JSON.parse(Buffer.concat(chunks).toString('utf8')); }
    catch (error) { throw Error('credentials_runtime_invalid'); }
    if (!Array.isArray(argv) || argv.length !== 4 || !argv.every(v => typeof v === 'string' && v.length > 0 && !v.includes('\0')) || argv[1] !== '-I' || argv[2] !== '-c') throw Error('credentials_runtime_invalid');
    // Preserve the stock bootstrap verbatim. runpy finds only this one module;
    // all Hermes imports still use the selected stock dependency generation.
    const module = `import sys, importlib.abc, importlib.util\nclass _UnboundCredentialsModule(importlib.abc.MetaPathFinder, importlib.abc.Loader):\n def find_spec(self, fullname, path=None, target=None):\n  return importlib.util.spec_from_loader(fullname, self) if fullname == '_unbound_credentials' else None\n def get_code(self, fullname):\n  return compile(${JSON.stringify(helper)}, '<unbound-credentials>', 'exec')\nsys.meta_path.insert(0, _UnboundCredentialsModule())\n`;
    return [argv[0], '-I', '-u', '-c', module + argv[3]];
  } finally {
    reader.releaseLock(); child.kill('SIGKILL'); await child.exited;
  }
}

/** Console-script installs retain their interpreter contract; managed launchers
 * must select their own dependency generation through stock's machine API. */
export async function hermesHelperCommand(hermes: string, helper: string, env: NodeJS.ProcessEnv,
  signal: AbortSignal, python?: string): Promise<string[]> {
  const script = realpathSync(hermes);
  const header = Buffer.alloc(4096), fd = openSync(script, 'r');
  let length: number; try { length = readSync(fd, header, 0, header.length, 0); } finally { closeSync(fd); }
  const shebang = header.subarray(0, length).toString('utf8').split('\n')[0] ?? '';
  const adjacent = process.platform === 'win32' ? [join(dirname(script), 'python.exe'), join(dirname(script), '..', 'python.exe')] : [join(dirname(script), 'python3'), join(dirname(script), 'python')];
  const shellLauncher = /^#!.*(?:\/|\s)(?:sh|bash|dash|zsh|ksh)(?:\s|$)/.test(shebang);
  const interpreter = python ?? (/^#!(\/[^\r\n \t]+python[0-9.]*)$/.exec(shebang)?.[1]) ?? (!shellLauncher ? adjacent.find(existsSync) : undefined);
  return interpreter ? [interpreter, '-u', '-c', helper] : credentialsRuntimeCommand(hermes, helper, env, signal);
}
