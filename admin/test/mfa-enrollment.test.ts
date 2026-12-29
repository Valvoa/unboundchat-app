// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
// @ts-expect-error -- Bun supplies the transpiler without @types/bun.
import { Transpiler } from 'bun';
import { decideMfaSetup, type MfaFactorSummary } from '../lib/auth/mfa-policy';

// Execute the page's actual initialization without mounting React or making
// network requests. Keep the private initializer private to the Next page.
const page = readFileSync(new URL('../app/mfa/page.tsx', import.meta.url), 'utf8');
const initialization = page.slice(
  page.indexOf('class MfaSetupFailure'),
  page.indexOf('function LoadingCard')
);
const compiled = new Transpiler({ loader: 'ts' }).transformSync(initialization);

function enrollmentHarness() {
  const factors = new Map<string, MfaFactorSummary>();
  const names = new Map<string, string>();
  const removed: string[] = [];
  let nextId = 0;
  const mfa = {
    async getAuthenticatorAssuranceLevel() {
      return { data: { currentLevel: 'aal1' }, error: null };
    },
    async listFactors() {
      return { data: { all: [...factors.values()] }, error: null };
    },
    async unenroll({ factorId }: { factorId: string }) {
      removed.push(factorId);
      factors.delete(factorId);
      names.delete(factorId);
      return { error: null };
    },
    async enroll({ friendlyName }: { friendlyName?: string }) {
      // Supabase requires nonempty friendly names to be unique per user.
      if (friendlyName && [...names.values()].includes(friendlyName)) {
        return { data: null, error: new Error('mfa_factor_name_conflict') };
      }
      const id = `factor-${++nextId}`;
      if (friendlyName) names.set(id, friendlyName);
      factors.set(id, { id, factor_type: 'totp', status: 'unverified' });
      return {
        data: { id, totp: { qr_code: 'synthetic-qr', secret: 'synthetic-key' } },
        error: null,
      };
    },
    async challengeAndVerify({ factorId }: { factorId: string }) {
      const factor = factors.get(factorId);
      assert.ok(factor, 'the authenticator issued to this tab must still exist');
      factors.set(factorId, { ...factor, status: 'verified' });
      return { error: null };
    },
  };
  const initialize = new Function(
    'createBrowserSupabase', 'decideMfaSetup', 'isAuthSessionMissingError',
    `${compiled}\nreturn initializeMfa;`
  )(
    () => ({ auth: { getUser: async () => ({ data: { user: { id: 'user' } }, error: null }), mfa } }),
    decideMfaSetup,
    () => false
  ) as () => Promise<{ kind: string; factorId: string }>;
  return { initialize, mfa, removed };
}

test('opening another setup preserves the first tab’s authenticator', async () => {
  const { initialize, mfa, removed } = enrollmentHarness();
  const first = await initialize();
  const second = await initialize();

  assert.equal(first.kind, 'enroll');
  assert.equal(second.kind, 'enroll');
  assert.notEqual(first.factorId, second.factorId);
  assert.deepEqual(removed, []);
  await mfa.challengeAndVerify({ factorId: first.factorId });
  await mfa.challengeAndVerify({ factorId: second.factorId });
});

test('simultaneous setups enroll independently without a friendly-name collision', async () => {
  const { initialize, mfa, removed } = enrollmentHarness();
  const [first, second] = await Promise.all([initialize(), initialize()]);

  assert.equal(first.kind, 'enroll');
  assert.equal(second.kind, 'enroll');
  assert.notEqual(first.factorId, second.factorId);
  assert.deepEqual(removed, []);
  await mfa.challengeAndVerify({ factorId: first.factorId });
  await mfa.challengeAndVerify({ factorId: second.factorId });
});
