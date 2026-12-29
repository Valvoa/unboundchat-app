// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { mkdirSync, mkdtempSync, rmSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { homedir } from 'node:os';
const enabled = process.env.UNBOUND_DESKTOP_STOCK_LIVE === '1';
test.skipIf(!enabled)('optional real stock display bridge on loopback', async () => {
  // Linux Unix-socket paths cap at 108 bytes. Keep the owned fixture home short.
  const root = mkdtempSync(join(import.meta.dir, 'l-'));
  for (const name of ['home', 'tmp', 'h', 'cache', 'config']) mkdirSync(join(root, name), { mode: 0o700 });
  const child = Bun.spawn([process.env.UNBOUND_TEST_HERMES_PYTHON ?? join(homedir(), 'hermes-venv/bin/python'), resolve(import.meta.dir, 'stock-live.fixture.py')], {
    cwd: root, stdin: 'ignore', stdout: 'pipe', stderr: 'pipe', env: {
      PATH: '/usr/bin:/bin', HOME: join(root, 'home'), TMPDIR: join(root, 'tmp'), HERMES_HOME: join(root, 'h'),
      XDG_CACHE_HOME: join(root, 'cache'), XDG_CONFIG_HOME: join(root, 'config'),
      PYTHONPATH: process.env.UNBOUND_TEST_HERMES_UPSTREAM ?? join(homedir(), 'src/hermes-agent'), PYTHONDONTWRITEBYTECODE: '1', PYTHONUNBUFFERED: '1', NO_PROXY: '*',
    },
  });
  const timeout = setTimeout(() => child.kill(), 20000);
  try {
    const [out, err, status] = await Promise.all([new Response(child.stdout).text(), new Response(child.stderr).text(), child.exited]);
    expect(err).toBe(''); expect(status).toBe(0);
    expect(out.trim()).toBe('STOCK_DISPLAY_LIVE_PASS watch=blocked control=allowed drop=held handback=released ticket=single_use');
  } finally { clearTimeout(timeout); if (child.exitCode === null) child.kill(); await child.exited; rmSync(root, { recursive: true, force: true }); }
}, 25000);
