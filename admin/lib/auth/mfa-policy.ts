// SPDX-License-Identifier: MIT
export type MfaAssuranceLevel =
  | 'aal1'
  | 'aal2'
  | (string & {})
  | null;

export interface MfaFactorSummary {
  readonly id: string;
  readonly factor_type: string;
  readonly status: string;
}

export type MfaSetupDecision =
  | { readonly kind: 'already-aal2' }
  | { readonly kind: 'challenge'; readonly factorId: string }
  | { readonly kind: 'enroll' };

export function decideMfaSetup(
  currentLevel: MfaAssuranceLevel,
  factors: readonly MfaFactorSummary[]
): MfaSetupDecision {
  if (currentLevel === 'aal2') {
    return { kind: 'already-aal2' };
  }

  const verifiedTotp = factors.find(
    (factor) => factor.factor_type === 'totp' && factor.status === 'verified'
  );
  if (verifiedTotp) {
    return { kind: 'challenge', factorId: verifiedTotp.id };
  }

  // An unverified factor may belong to setup in another tab or session.
  return { kind: 'enroll' };
}

export function isSixDigitMfaCode(code: string): boolean {
  return /^[0-9]{6}$/.test(code);
}
