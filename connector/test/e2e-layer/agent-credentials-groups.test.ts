// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { readFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { credentialGroups, credentialScenario } from './agent-credentials.scenario';
import baseline from './agent-credentials-baseline.json';

test('credentials groups form an exact disjoint union of the unchanged original registrations', () => {
  const all = credentialScenario('all', true);
  const selected = credentialGroups.flatMap(group => credentialScenario(group, true));
  expect(selected.length).toBe(all.length);
  expect(new Set(selected).size).toBe(all.length);
  expect(selected.sort()).toEqual(all.sort());
  const source = readFileSync(new URL('./agent-credentials.scenario.ts', import.meta.url), 'utf8');
  const body = source.slice(source.indexOf('// Stock Python/process-recovery'), source.lastIndexOf('\n  };'));
  // The historical body pin still covers every byte outside this reviewed
  // validation fixture. Both it and the original surrounding body stay pinned.
  const start = body.indexOf("stockHermesTest('real stock venv validates before saving");
  const end = body.indexOf("\nstockHermesTest('real stock AuthError", start);
  expect(start).toBeGreaterThanOrEqual(0);
  expect(end).toBeGreaterThan(start);
  expect(createHash('sha256').update(body.slice(start, end)).digest('hex')).toBe('7123348dc15ad35b969545cc4c097ca8d0e23e59f47cdf905b4268a42350083b');
  const original = [
    "stockHermesTest('real stock venv validates before saving, with local HTTP doubles only', async ({ python, upstream }) => {",
    "  const prefix = `",
    "import httpx, os",
    "original_client = httpx.AsyncClient",
    "class LocalClient(original_client):",
    "    def __init__(self, *args, **kwargs):",
    "        kwargs['transport'] = httpx.MockTransport(lambda request: httpx.Response(int(os.environ['TEST_STATUS'])))",
    "        super().__init__(*args, **kwargs)",
    "httpx.AsyncClient = LocalClient",
    "`;",
    "  for (const status of ['401', '503', '429']) {",
    "    const home = join(dir, 'stock-validation-' + status);",
    "    const child = new HermesCredentialsProcess('default', { hermes: stockHermesEntryPoint(home, python), python,",
    "      env: { PATH: Bun.env.PATH, HOME: home, HERMES_HOME: home, PYTHONPATH: upstream, PYTHONDONTWRITEBYTECODE: '1', TEST_STATUS: status },",
    "      helper: prefix + credentialsHelper });",
    "    if (status === '429') {",
    "      await child.setKey(setKey as any);",
    "      const auth = JSON.parse(readFileSync(join(home, 'auth.json'), 'utf8'));",
    "      expect(auth.credential_pool.openrouter).toHaveLength(1);",
    "      expect((await child.status()).providers).toContainEqual({ provider: 'openrouter', auth: 'api_key' });",
    "    } else {",
    "      await expect(child.setKey(setKey as any)).rejects.toThrow(status === '401' ? 'credentials_key_rejected' : 'credentials_validation_failed');",
    "      expect(existsSync(join(home, 'auth.json'))).toBe(false);",
    "    }",
    "  }",
    "}, 20000);",
    "",
  ].join('\n');
  const normalized = body.slice(0, start) + original + body.slice(end);
  expect(createHash('sha256').update(normalized).digest('hex')).toBe(baseline.bodySha256);
});

test('credential entrypoints retain the single-suite native receipt shape', async () => {
  const { mkdtempSync, rmSync } = await import('node:fs');
  const { join } = await import('node:path');
  const root = new URL('../../../build/', import.meta.url).pathname;
  const scratch = mkdtempSync(join(root, 'credential-receipt-'));
  try {
    const report = join(scratch, 'junit.xml');
    const child = Bun.spawn([Bun.which('bun')!, 'test', './test/e2e-layer/agent-credentials-d.test.ts',
      '--test-name-pattern=credential fixtures stay under the OS temporary directory',
      '--reporter=junit', `--reporter-outfile=${report}`], {
      cwd: new URL('../../', import.meta.url).pathname, stdout: 'ignore', stderr: 'pipe',
      env: { ...Bun.env, TMPDIR: scratch, PYTHONDONTWRITEBYTECODE: '1' },
    });
    const error = new Response(child.stderr).text();
    expect(await child.exited, await error).toBe(0);
    const xml = readFileSync(report, 'utf8');
    expect(xml.match(/<testsuite\s/g)?.length).toBe(1);
    expect(xml).toContain('file="test/e2e-layer/agent-credentials-d.test.ts"');
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});
