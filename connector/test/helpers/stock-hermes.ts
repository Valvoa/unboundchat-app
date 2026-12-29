// SPDX-License-Identifier: MIT
import { test } from 'bun:test';
import { accessSync, constants, statSync, mkdirSync, writeFileSync } from 'node:fs';
import { isAbsolute, join } from 'node:path';

type Fixtures = { python: string; upstream: string };
type Environment = Record<string, string | undefined>;

export function stockHermesFixtures(env: Environment = Bun.env, native = false): Fixtures {
  const prefix = native ? 'UNBOUND_TEST_HERMES_NATIVE' : 'UNBOUND_TEST_HERMES';
  const python = env[prefix + '_PYTHON'] ?? '';
  const upstream = env[prefix + '_UPSTREAM'] ?? '';
  try {
    if (!isAbsolute(python) || !isAbsolute(upstream)) throw Error('absolute_paths_required');
    accessSync(python, constants.X_OK);
    if (!statSync(python).isFile() || !statSync(join(upstream, 'hermes_cli/auth.py')).isFile()) throw Error('stock_fixture_invalid');
    if (native) for (const module of ['session_controls', 'run_runtime', 'run_bootstrap', 'runtime_ownership', 'run_api']) {
      if (!statSync(join(upstream, 'gateway', module + '.py')).isFile()) throw Error('native_fixture_invalid');
    }
  } catch (error) {
    throw Error(`Stock Hermes fixtures missing or invalid: set ${prefix}_PYTHON to the prepared stock Python and ${prefix}_UPSTREAM to its source checkout.`, { cause: error });
  }
  return { python, upstream };
}

export function allowMissingHermesFixtures(env: Environment = Bun.env): boolean {
  return env.UNBOUND_ALLOW_MISSING_HERMES_FIXTURES === '1'
    && env.CI !== '1' && env.CI?.toLowerCase() !== 'true'
    && env.GITHUB_ACTIONS?.toLowerCase() !== 'true';
}

export function stockHermesTest(name: string, body: (fixtures: Fixtures) => Promise<void>, timeout?: number, native = false) {
  if (allowMissingHermesFixtures()) {
    try { stockHermesFixtures(Bun.env, native); }
    catch (error) {
      console.warn(`SKIP ${name}: ${error instanceof Error ? error.message : 'stock_fixture_invalid'} Explicit local UNBOUND_ALLOW_MISSING_HERMES_FIXTURES=1 opt-out.`);
      test.skip(name, () => {});
      return;
    }
  }
  test(name, () => body(stockHermesFixtures(Bun.env, native)), timeout);
}

/** Model the stock console script separately from the read-only prepared Python.
 * Its fixture interpreter can be group-writable; the Hermes entry point must
 * still meet the same ownership and executable-mode policy as a real install.
 */
export function stockHermesEntryPoint(home: string, python: string): string {
  const bin = join(home, '.local/bin');
  mkdirSync(bin, { recursive: true, mode: 0o700 });
  const binary = join(bin, 'hermes');
  writeFileSync(binary, `#!${python}\nfrom hermes_cli.main import main\nmain()\n`, { mode: 0o700, flag: 'wx' });
  return binary;
}
