// SPDX-License-Identifier: MIT
import { describe, expect, test } from 'bun:test';
import { readFileSync } from 'node:fs';
import { createElement } from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import DataDeletionPage, { metadata } from './page';

const source = (path: string) =>
  readFileSync(new URL(path, import.meta.url), 'utf8');
const normalize = (text: string) => text.replace(/\s+/g, ' ').trim();

describe('partial data deletion guidance', () => {
  test('offers account-preserving controls with the app labels and scope', () => {
    const body = renderToStaticMarkup(createElement(DataDeletionPage));
    const labels = JSON.parse(source('../../../lib/l10n/app_en.arb'));

    expect(body).toContain('Delete some of your data without deleting your account');
    expect(body).toContain('UnboundChat · Developer: project owner, an individual');
    for (const key of [
      'advancedSettings', 'data', 'syncSettings', 'dangerZone',
      'deleteAllConversations', 'deleteAll', 'delete', 'wipeCloudData',
      'syncAttachments', 'about', 'helpImproveApp',
    ]) {
      expect(body).toContain(labels[key]);
    }
    expect(body).toContain('Wipe &amp; Sign Out All');
    for (const copy of [
      'On desktop, open Settings → Danger Zone instead.',
      'Delete agent chats individually from the chat list.',
      'when sync completes',
      'Encrypted deletion records can remain on the server',
      'messages remain synced',
      'local data are kept; all devices are signed out',
      'it does not recall data already delivered',
      'Usage-cost records of a deleted chat (model, cost, token counts, time, and identifiers) also remain and are readable by us. Use Wipe Cloud Data below to remove both.',
      'A crash before reporting has fully shut down may still be sent',
    ]) {
      expect(body).toContain(copy);
    }
    expect(body).toContain('href="/account-deletion/"');
    expect(body).toMatch(/href="\/privacy\/?"/);
    expect(metadata.alternates?.canonical).toBe('https://unboundchat.net/data-deletion/');
    expect(source('../../components/Footer.tsx')).toContain('/data-deletion/');
    expect(body).not.toMatch(/TODO|TBD|\[placeholder\]|coming soon|example\.com/i);
    expect(body).not.toContain('Deletion is immediate');
  });

  test('retention wording stays identical to the privacy policy', () => {
    const page = normalize(source('./page.tsx'));
    const privacy = normalize(source('../privacy/page.tsx'));
    for (const copy of [
      'Structured log events have a 30-day target that starts when the server receives them, not when they happened on your device.',
      'Daily usage counters, feature counts, and milestones use a separate cutoff of 210 UTC days.',
      'Messages on our relay and mailbox expire. Today, Simple-mode messages and Encrypted-mode envelopes are kept for up to 28 days; if you buy a plan with longer history, its stated period applies. An encrypted mailbox that none of your devices has used for 90 days is deleted with its data.',
      'Simple-mode chat titles and security and operational metadata can be kept longer.',
      'Support email is retained as needed for support, security, operations, and legal obligations. If a native support report was also saved in our database, that copy has a target of 365 days, or 30 days after we close the request; we can hold it longer for support, security, or legal reasons.',
      'Already-delivered diagnostics follow the targets of 30 days for log events and 210 days for usage counts',
      'Crash reports at Sentry follow the retention schedule of our Sentry plan. Infrastructure or provider backups may age out under the relevant provider&apos;s retention schedule.',
    ]) {
      expect(page).toContain(copy);
      expect(privacy).toContain(copy);
    }
  });
});
