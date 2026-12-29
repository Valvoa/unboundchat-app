// SPDX-License-Identifier: MIT
export const ACCOUNT_DELETION_ENDPOINT = '/api/account-deletion';

export const ACCOUNT_TYPES = [
  'email',
  'google',
  'apple',
  'recovery_phrase',
] as const;

export type AccountType = (typeof ACCOUNT_TYPES)[number];

export type AccountDeletionRequest = {
  accountIdentifier: string;
  replyEmail: string;
  accountType: AccountType | '';
  confirmed: boolean;
  turnstileToken: string;
};

export function buildAccountDeletionRequest(
  formData: FormData,
  turnstileToken: string
): AccountDeletionRequest {
  const accountType = requiredString(formData, 'accountType');
  return {
    accountIdentifier: requiredString(formData, 'accountIdentifier'),
    replyEmail: requiredString(formData, 'replyEmail'),
    accountType: ACCOUNT_TYPES.includes(accountType as AccountType)
      ? (accountType as AccountType)
      : '',
    confirmed: formData.get('confirmed') === 'on',
    turnstileToken,
  };
}

function requiredString(formData: FormData, key: string): string {
  const value = formData.get(key);
  return typeof value === 'string' ? value : '';
}
