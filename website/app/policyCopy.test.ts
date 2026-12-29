// SPDX-License-Identifier: MIT
import { describe, expect, test } from 'bun:test';
import { readFileSync } from 'node:fs';

function source(relativePath: string): string {
  return readFileSync(new URL(relativePath, import.meta.url), 'utf8');
}

describe('public policy copy', () => {
  test('discloses every implemented remote processing path', () => {
    const privacy = source('./privacy/page.tsx');

    for (const disclosure of [
      'Supabase Edge Function',
      'Backblaze (B2)',
      'https://www.backblaze.com/company/policy/privacy',
      'OpenRouter',
      'OpenAI',
      'Google',
      'Sign in with Apple',
      'Sentry',
      'RevenueCat',
      'Stripe',
      'Cloudflare Worker',
      'Turnstile',
      'Cloudflare Email Service',
      'Gmail inbox',
      'Reddit pixel',
      'website account-deletion form',
      'S3-compatible service',
      'SMB network share',
    ]) {
      expect(privacy).toContain(disclosure);
    }
  });

  test('keeps account, encryption, and deletion boundaries explicit', () => {
    const privacy = source('./privacy/page.tsx');
    const security = source('./security/page.tsx');
    const support = source('./support/page.tsx');
    const terms = source('./terms/page.tsx');
    const homeComponents = ['Hero', 'Connect', 'PocketAgent', 'GetStarted', 'NoAccount', 'OwnKey', 'Plans', 'Download', 'Faq', 'Closing'].map((name) => source(`../components/${name}.tsx`)).join('\n');

    expect(privacy).toContain('For email, Google, and Apple accounts');
    expect(privacy).toContain('versioned Argon2id-based');
    expect(privacy).toContain('used with Supabase');
    expect(privacy).toContain('durable server-side cleanup process');
    expect(privacy).toContain('detailed server-side deletion receipt is retained for 30');
    expect(privacy).toContain('minimal permanent security tombstone');
    expect(privacy).toContain('/account-deletion/');
    expect(privacy).toContain('does not cancel a Google Play subscription');
    expect(privacy).toContain('persistent random installation');
    expect(privacy).toContain('server-keyed client bucket');
    expect(privacy).toContain('optional bounded diagnostic-log');
    expect(privacy).toContain('Sentry can infer approximate country');
    expect(privacy).toContain('unprotected backup or export');
    expect(security).toContain('account and operational metadata');
    expect(support).toContain('separate sync passphrase');
    expect(terms).toContain('Apple builds do not offer Pro');

    const publicCopy = [
      privacy,
      security,
      support,
      terms,
      homeComponents,
      source('../components/Privacy.tsx'),
    ].join('\n');
    expect(publicCopy).not.toContain('Deletion is immediate and permanent');
    expect(publicCopy).not.toContain('no copies, no backups');
    expect(publicCopy).not.toContain('We never see, store, or have access');
    expect(publicCopy).not.toContain('using PBKDF2 key derivation (100,000');
    expect(publicCopy).not.toContain('No subscriptions to us');
    expect(publicCopy).not.toContain('Wipe your cloud data anytime with one tap');
    expect(publicCopy).not.toContain('Delete your data anytime');
    expect(publicCopy).not.toContain('we read every message');
    expect(publicCopy).not.toContain('5 Languages');
    expect(publicCopy).not.toContain('Web3Forms');
    expect(publicCopy).not.toContain('Your data stays on your device by default');
    expect(publicCopy).not.toContain('The phrase itself is never sent anywhere');
    expect(publicCopy).not.toContain('complete transparency');
  });

  test('explains support processing next to the form', () => {
    const contactForm = source('../components/ContactForm.tsx');

    expect(contactForm).toContain('Cloudflare verifies and forwards');
    expect(contactForm).toContain('Gmail inbox');
    expect(contactForm).toContain('/privacy/');
  });

  test('keeps the public deletion resource complete and data-minimized', () => {
    const page = source('./account-deletion/page.tsx');
    const form = source('../components/AccountDeletionForm.tsx');
    const request = source('../lib/accountDeletionRequest.ts');
    const footer = source('../components/Footer.tsx');

    expect(page).toContain('UnboundChat, offered by the project owner, an individual');
    expect(page).toContain('without reinstalling or');
    expect(page).toContain('Settings → Advanced Settings → Danger zone');
    expect(page).toContain('detailed deletion receipt is retained for 30 days');
    expect(page).toContain('permanent security tombstone');
    expect(page).toContain('does not cancel a Google Play subscription');
    expect(form).toContain('Never submit your password, recovery phrase');
    expect(form).toContain('ownership, fulfill the request');
    expect(request).toContain("'/api/account-deletion'");
    expect(request).not.toContain('message:');
    expect(request).not.toContain('name:');
    expect(footer).toContain('/account-deletion/');
  });
});
