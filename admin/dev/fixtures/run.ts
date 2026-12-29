// SPDX-License-Identifier: MIT
import { spawn } from 'node:child_process';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { assertFixtureMode } from './gate';
import { FIXTURE_ADMIN_EMAIL, startFixtureServer } from './server';

// Local design harness: `ADMIN_FIXTURES=1 bun run fixtures`. Starts the fake
// backend and `next dev` pointed at it, then prints the sign-in URL.
assertFixtureMode(process.env);

const here = path.dirname(fileURLToPath(import.meta.url));
const adminRoot = path.resolve(here, '../..');
const backendPort = Number(process.env.FIXTURE_BACKEND_PORT ?? 54329);
const appPort = Number(process.env.FIXTURE_APP_PORT ?? 3001);
const supabaseUrl = `http://127.0.0.1:${backendPort}`;
const appOrigin = `http://127.0.0.1:${appPort}`;

startFixtureServer({ port: backendPort, appOrigin, supabaseUrl });

const next = spawn(process.execPath.endsWith('bun') ? 'node' : process.execPath, [
  path.join(adminRoot, 'node_modules/next/dist/bin/next'), 'dev', '--port', String(appPort), '--hostname', '127.0.0.1',
], {
  cwd: adminRoot,
  stdio: 'inherit',
  env: {
    ...process.env,
    NODE_ENV: 'development',
    ADMIN_FIXTURES: '1',
    NEXT_PUBLIC_SUPABASE_URL: supabaseUrl,
    NEXT_PUBLIC_SUPABASE_ANON_KEY: 'fixture-anon-key',
    SUPABASE_SERVICE_ROLE_KEY: 'fixture-service-role-key',
    ADMIN_EMAIL: FIXTURE_ADMIN_EMAIL,
    ADMIN_ORIGIN: appOrigin,
    SENTRY_AUTH_TOKEN: 'fixture',
    SENTRY_ORG: 'unbound',
    SENTRY_PROJECT: 'app',
    ADMIN_FIXTURE_SENTRY_BASE: `${supabaseUrl}/sentry/api/0`,
    NODE_OPTIONS: `--import=${path.join(here, 'sentry-preload.mjs')}`,
  },
});

console.log(`\nFixture console: open ${supabaseUrl}/__fixtures/signin (sets a fake aal2 session, then redirects).`);
console.log(`Scenarios: ${supabaseUrl}/__fixtures/scenario?name=default|empty|error|slow\n`);

const stop = () => {
  next.kill('SIGTERM');
  process.exit(0);
};
process.on('SIGINT', stop);
process.on('SIGTERM', stop);
next.on('exit', (code) => process.exit(code ?? 0));
