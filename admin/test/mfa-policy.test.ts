// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { describe, test } from 'node:test';
import {
  decideMfaSetup,
  isSixDigitMfaCode,
  type MfaFactorSummary,
} from '../lib/auth/mfa-policy';

function factor(
  id: string,
  factorType: string,
  status: string
): MfaFactorSummary {
  return { id, factor_type: factorType, status };
}

describe('decideMfaSetup', () => {
  test('routes an aal2 session without challenging an enrolled factor', () => {
    assert.deepEqual(
      decideMfaSetup('aal2', [factor('verified-totp', 'totp', 'verified')]),
      { kind: 'already-aal2' }
    );
  });

  test('challenges a verified TOTP factor for an aal1 session', () => {
    assert.deepEqual(
      decideMfaSetup('aal1', [
        factor('unverified-totp', 'totp', 'unverified'),
        factor('verified-totp', 'totp', 'verified'),
      ]),
      { kind: 'challenge', factorId: 'verified-totp' }
    );
  });

  test('starts enrollment without claiming another setup’s unverified factors', () => {
    assert.deepEqual(
      decideMfaSetup('aal1', [
        factor('other-tab-totp-1', 'totp', 'unverified'),
        factor('verified-phone', 'phone', 'verified'),
        factor('other-tab-totp-2', 'totp', 'unverified'),
      ]),
      { kind: 'enroll' }
    );
  });

  test('does not treat an unknown future assurance level as aal2', () => {
    assert.deepEqual(
      decideMfaSetup('aal3', [
        factor('verified-totp', 'totp', 'verified'),
      ]),
      { kind: 'challenge', factorId: 'verified-totp' }
    );
  });

});

describe('isSixDigitMfaCode', () => {
  test('accepts exactly six decimal digits, including a leading zero', () => {
    assert.equal(isSixDigitMfaCode('012345'), true);
    assert.equal(isSixDigitMfaCode('987654'), true);
  });

  test('rejects codes with the wrong length or non-digit characters', () => {
    for (const code of ['12345', '1234567', '123 456', '12345a', '１２３４５６', '']) {
      assert.equal(isSixDigitMfaCode(code), false, `expected ${JSON.stringify(code)} to be invalid`);
    }
  });
});
