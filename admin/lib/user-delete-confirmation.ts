// SPDX-License-Identifier: MIT
export function deletionConfirmationPhrase(email: string | null | undefined): string {
  return email?.trim() || 'DELETE';
}

export function matchesDeletionConfirmation(
  input: string,
  email: string | null | undefined
): boolean {
  const expected = deletionConfirmationPhrase(email);
  return email?.trim()
    ? input.trim().toLowerCase() === expected.toLowerCase()
    : input.trim() === expected;
}
