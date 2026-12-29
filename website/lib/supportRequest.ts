// SPDX-License-Identifier: MIT
export const SUPPORT_ENDPOINT = '/api/support';

export type WebsiteSupportRequest = {
  name: string;
  email: string;
  subject: string;
  message: string;
  turnstileToken: string;
};

export function buildWebsiteSupportRequest(
  formData: FormData,
  turnstileToken: string,
): WebsiteSupportRequest {
  return {
    name: requiredString(formData, 'name'),
    email: requiredString(formData, 'email'),
    subject: requiredString(formData, 'subject'),
    message: requiredString(formData, 'message'),
    turnstileToken,
  };
}

function requiredString(formData: FormData, key: string): string {
  const value = formData.get(key);
  return typeof value === 'string' ? value : '';
}
