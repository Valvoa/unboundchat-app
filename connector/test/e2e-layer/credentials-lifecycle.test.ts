// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { tmpdir } from 'node:os';
import { stockHermesTest } from '../helpers/stock-hermes';

const fixture = new URL('../fixtures/credentials-lifecycle.py', import.meta.url).pathname;
const lifecycleHome = () => mkdtempSync(join(tmpdir(), 'connector-lifecycle-'));

test('credentials lifecycle fixtures stay under the OS temporary directory', () => {
  const home = lifecycleHome();
  try { expect(dirname(home)).toBe(tmpdir()); }
  finally { rmSync(home, { recursive: true, force: true }); }
});

for (const native of [false, true]) {
  stockHermesTest(`stock ${native ? 'v0.22.5' : 'v0.22.2'} lifecycle double preserves Popen annotations and real child spawning`, async ({ python, upstream }) => {
    const home = lifecycleHome();
    try {
      // Python 3.14 defers stock's Popen | None annotation; evaluate it here
      // explicitly so the regression also detects the broken double there.
      const code = readFileSync(fixture, 'utf8') + `
assert subprocess.Popen | None
from hermes_cli import web_server
child = subprocess.Popen([os.sys.executable, '-c', 'import os; assert os.environ["HERMES_HOME"]; print("child_ok")'], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
out, err = child.communicate(timeout=30)
assert child.returncode == 0 and out.strip() == b'child_ok'
manual = subprocess.Popen(['hermes', 'gateway', 'restart'])
assert manual.wait() == 0
assert [json.loads(line)['verb'] for line in (lifecycle_home / 'round6-events.jsonl').read_text().splitlines()] == ['start']
`;
      const child = Bun.spawn([python, '-c', code], {
        env: { PATH: Bun.env.PATH, HOME: home, HERMES_HOME: home, PYTHONPATH: upstream, PYTHONDONTWRITEBYTECODE: '1', ROUND6_FIXTURE: fixture },
        stdout: 'ignore', stderr: 'ignore',
      });
      expect(await child.exited).toBe(0);
    } finally {
      rmSync(home, { recursive: true, force: true });
    }
  }, 60000, native);
}
