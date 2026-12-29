// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { mkdtempSync, writeFileSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { HermesCredentialsProcess } from '../../src/core/hermes-credentials-process';

for (const phase of ['startup', 'inference'] as const) {
  test(`verification ${phase} has a separate bounded budget and joins its helper`, async () => {
    const root = mkdtempSync(join(tmpdir(), 'verify-ready-'));
    let entered!: () => void, release!: () => void, ready!: () => void, finish!: () => void;
    const starting = new Promise<void>(resolve => { entered = resolve; });
    const released = new Promise<void>(resolve => { release = resolve; });
    const finished = new Promise<void>(resolve => { finish = resolve; });
    const inference = new Promise<void>(resolve => { ready = resolve; });
    const server = Bun.serve({ hostname: '127.0.0.1', port: 0, async fetch(request) {
      if (new URL(request.url).pathname === '/startup') {
        entered(); await released;
      } else await finished;
      return new Response(null, { status: 204 });
    } });
    const hermes = join(root, 'hermes');
    writeFileSync(hermes, '#!/usr/bin/python3\n', { mode: 0o700 });
    let now = 0;
    let deadline: { at: number; expire: () => void; cancelled: boolean };
    const codes: string[] = [];
    const runner = new HermesCredentialsProcess('default', { hermes, python: '/usr/bin/python3',
      env: { HOME: root, HERMES_HOME: root },
      helper: `import json,sys,urllib.request
request = json.loads(sys.stdin.readline())
if request['command'] == 'status':
    print(json.dumps({'command':'status','providers':[], 'default_provider':'openrouter','default_model':'chosen/model'}), flush=True)
else:
    urllib.request.urlopen('http://127.0.0.1:${server.port}/startup').read()
    print(json.dumps({'type':'ready'}), flush=True)
    urllib.request.urlopen('http://127.0.0.1:${server.port}/inference').read()
`,
      scheduleTimeout: (expire, ms) => {
        const scheduled = { at: now + ms, expire, cancelled: false };
        deadline = scheduled;
        return () => { scheduled.cancelled = true; };
      },
      log: code => { codes.push(code); if (code === 'credentials_verify_ready') ready(); },
    });
    let settled = false;
    const result = runner.verify().finally(() => { settled = true; });
    const outcome = result.then(result => ({ result, error: undefined }), error => ({ result: undefined, error }));
    const advance = (ms: number) => {
      now += ms;
      if (!deadline.cancelled && now >= deadline.at) deadline.expire();
    };
    try {
      await starting;
      expect(deadline!.at).toBe(60_000);
      advance(59_999);
      expect(settled).toBe(false);
      if (phase === 'inference') {
        const startup = deadline!;
        release(); await inference;
        expect(startup.cancelled).toBe(true);
        expect(deadline!.at - now).toBe(14_000);
        advance(13_999);
        expect(settled).toBe(false);
      }
      advance(1);
      expect((await outcome).error).toBeUndefined();
      expect((await outcome).result?.state).toBe('unknown');
      expect(deadline!.cancelled).toBe(true);
      expect(codes).toContain('credentials_verify_timed_out');
      expect(codes.includes('credentials_verify_ready')).toBe(phase === 'inference');
      expect(codes.includes('credentials_verify_startup_timed_out')).toBe(phase === 'startup');
    } finally {
      release(); finish(); await runner.close(); await outcome;
      server.stop(true); rmSync(root, { recursive: true, force: true });
    }
  // Real Python/loopback startup measured 3.4 s under the CPU load fixture;
  // only the injected clock measures the operation deadlines.
  }, 15_000);
}
