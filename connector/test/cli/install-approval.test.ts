// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { generateKeyPairSync, sign, createHash } from 'node:crypto';
import { chmod, mkdir, mkdtemp, readFile, rm, symlink, writeFile } from 'node:fs/promises';
import { join } from 'node:path';

async function fixture(engine: 'hermes' | 'openclaw', approval: 'ok' | 'missing' | 'failed', status?: string, pendingAfter = 0) {
  const root = await mkdtemp(join(import.meta.dir, '.approval-'));
  try {
    const bin = join(root, 'bin'), release = join(root, 'v0.1.0');
    await mkdir(bin); await mkdir(release);
    // Deliberately isolate PATH so a host OpenClaw installation cannot be used.
    for (const name of ['uname', 'openssl', 'curl', 'awk', 'sha256sum', 'mktemp', 'cat', 'wc', 'mkdir', 'install', 'mv', 'rm', 'chmod', 'cp']) {
      const path = Bun.which(name); if (!path) throw Error(`fixture_missing_${name}`);
      await symlink(path, join(bin, name));
    }
    await writeFile(join(bin, 'sleep'), '#!/bin/sh\nexit 0\n', { mode: 0o755 });
    await writeFile(join(bin, 'date'), '#!/bin/sh\nn=0; [ ! -f "$HOME/clock" ] || read -r n < "$HOME/clock"; n=$((n+1)); echo "$n" > "$HOME/clock"; echo "$n"\n', { mode: 0o755 });
    if (approval !== 'missing') await writeFile(join(bin, 'openclaw'), `#!/bin/sh\nprintf '%s\\n' "$@" >> "$HOME/argv"\necho private-child-output\nexit ${approval === 'ok' ? 0 : 1}\n`, { mode: 0o755 });
    await writeFile(join(root, 'status'), status ?? 'OpenClaw install approval: openclaw devices approve reported-request_7\n');
    const binary = Buffer.from('#!/bin/sh\ncase "$1" in install) if [ -n "$CONNECTOR_INSTALL_TARGET" ]; then mkdir -p "$HOME/.local/bin"; cp "$0" "$CONNECTOR_INSTALL_TARGET"; fi; exit 0;; status) echo status >> "$HOME/polls"; n=0; while read -r line; do n=$((n+1)); done < "$HOME/polls"; if [ "$n" -gt "$FIXTURE_PENDING_AFTER" ]; then cat "$HOME/status"; fi;; esac\n');
    const artifact = `unbound-connector-linux-${process.arch === 'arm64' ? 'arm64' : 'x64'}`;
    await writeFile(join(release, artifact), binary);
    const hash = createHash('sha256').update(binary).digest('hex');
    const manifest = '{\n  "version": "0.1.0",\n  "hermesMinVersion": "0.22.2",\n  "createdAt": "2026-10-25T00:00:00Z",\n  "artifacts": [\n' + ['x64', 'arm64'].map(arch => `    {"name":"unbound-connector-linux-${arch}","sha256":"${hash}","size":${binary.length}}`).join(',\n') + '\n  ]\n}\n';
    const keys = generateKeyPairSync('ed25519');
    await writeFile(join(release, 'manifest.json'), manifest);
    await writeFile(join(release, 'manifest.json.sig'), sign(null, Buffer.from(manifest), keys.privateKey));
    const installer = (await readFile(new URL('../../packaging/install.sh', import.meta.url), 'utf8')).replace('@CONNECTOR_RELEASE_PUBLIC_KEY@', keys.publicKey.export({ type: 'spki', format: 'pem' }).toString().trim());
    const script = join(root, 'install.sh'); await writeFile(script, installer); await chmod(script, 0o700);
    const child = Bun.spawn(['/bin/sh', script, '--user', '--engine', engine, '--pair', 'private-setup-code'], {
      env: { ...process.env, HOME: root, TMPDIR: root, PATH: bin, CONNECTOR_RELEASE_BASE_URL: `file://${root}`, FIXTURE_PENDING_AFTER: String(pendingAfter) }, stdout: 'pipe', stderr: 'pipe',
    });
    const [stdout, stderr, code] = await Promise.all([new Response(child.stdout).text(), new Response(child.stderr).text(), child.exited]);
    return { code, text: stdout + stderr, argv: await Bun.file(join(root, 'argv')).exists() ? await readFile(join(root, 'argv'), 'utf8') : '', polls: await Bun.file(join(root, 'polls')).exists() ? (await readFile(join(root, 'polls'), 'utf8')).trim().split('\n').length : 0 };
  } finally { await rm(root, { recursive: true, force: true }); }
}

test('installer approves only its reported request once, without child output', async () => {
  const result = await fixture('openclaw', 'ok', 'OpenClaw pairing pending. Run openclaw devices approve unrelated-request\nOpenClaw install approval: openclaw devices approve reported-request_7\n');
  expect(result.code).toBe(0);
  expect(result.argv).toBe('devices\napprove\nreported-request_7\n');
  expect(result.text).toContain('Approved this connector in OpenClaw.');
  expect(result.text).not.toContain('private-child-output');
  expect(result.polls).toBe(1);
});
for (const outcome of ['missing', 'failed'] as const) test(`installer gives exact owner command when OpenClaw is ${outcome}`, async () => {
  const result = await fixture('openclaw', outcome);
  expect(result.code).toBe(0);
  expect(result.text).toContain('openclaw devices approve reported-request_7');
  expect(result.text).toContain('The app shows this command too.');
  expect(result.text).not.toContain('Approved this connector');
  expect(result.text).not.toContain('private-child-output');
  expect(result.argv).toBe(outcome === 'failed' ? 'devices\napprove\nreported-request_7\n' : '');
  expect(result.polls).toBe(1);
});
test('installer never inspects or approves OpenClaw on Hermes', async () => {
  const result = await fixture('hermes', 'ok');
  expect(result.code).toBe(0); expect(result.argv).toBe(''); expect(result.polls).toBe(0);
});
test('installer bounds waiting and refuses ambiguous or invalid pending IDs', async () => {
  for (const status of ['', 'OpenClaw pairing pending. Run openclaw devices approve unrelated-request\n', 'OpenClaw install approval: openclaw devices approve bad;id\n', 'OpenClaw install approval: openclaw devices approve one\nOpenClaw install approval: openclaw devices approve two\n']) {
    const result = await fixture('openclaw', 'ok', status);
    expect(result.code).toBe(0); expect(result.argv).toBe(''); expect(result.polls).toBeLessThanOrEqual(20);
    expect(result.text).toContain('pending request');
  }
});


test('installer waits for its reported request before approving exactly once', async () => {
  const result = await fixture('openclaw', 'ok', undefined, 2);
  expect(result.code).toBe(0); expect(result.polls).toBe(3);
  expect(result.argv).toBe('devices\napprove\nreported-request_7\n');
  expect(result.text).toContain('Approved this connector in OpenClaw.');
});
