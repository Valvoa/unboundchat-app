// SPDX-License-Identifier: MIT
const TURNSTILE_TEST_KEY_PREFIX = /^[123]x0{10,}/;

export function productionConfigError(
  siteKey: string | undefined
): string | null {
  const normalized = siteKey?.trim() ?? '';
  if (!normalized) {
    return 'NEXT_PUBLIC_TURNSTILE_SITE_KEY is required for deployable public forms.';
  }
  if (TURNSTILE_TEST_KEY_PREFIX.test(normalized)) {
    return 'NEXT_PUBLIC_TURNSTILE_SITE_KEY must not use a Cloudflare test site key for production.';
  }
  return null;
}

if (import.meta.main) {
  const error = productionConfigError(
    process.env.NEXT_PUBLIC_TURNSTILE_SITE_KEY
  );
  if (error) {
    console.error(error);
    process.exit(1);
  }
}
