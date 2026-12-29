// SPDX-License-Identifier: MIT
import { describe, expect, test } from 'bun:test';

import { readFileSync, readdirSync } from 'node:fs';

import * as policy from './redditConsent';

const { redditPixelAllowed } = policy;

describe('Reddit pixel consent boundary', () => {
  test('loads only after explicit grant', () => {
    expect(redditPixelAllowed(undefined)).toBe(false);
    expect(redditPixelAllowed(null)).toBe(false);
    expect(redditPixelAllowed('denied')).toBe(false);
    expect(redditPixelAllowed('granted')).toBe(true);
  });

  test('never loads on the account deletion route', () => {
    expect(redditPixelAllowed('granted', '/account-deletion')).toBe(false);
    expect(redditPixelAllowed('granted', '/account-deletion/')).toBe(false);
    expect(redditPixelAllowed('granted', '/privacy/')).toBe(true);
  });
});


describe('fresh document policy', () => {
  test('reloads a tracked document only on the deletion route', () => {
    for (const path of ['/account-deletion', '/account-deletion/']) {
      expect(policy.requiresFreshDocument(path, true)).toBe(true);
      expect(policy.requiresFreshDocument(path, false)).toBe(false);
    }
    for (const path of ['/', '/privacy/', '/support/']) {
      expect(policy.requiresFreshDocument(path, true)).toBe(false);
      expect(policy.requiresFreshDocument(path, false)).toBe(false);
    }
  });

  test('withdrawal reloads based on document state, without a persistence input', () => {
    for (const nextConsent of ['denied', null] as const) {
      expect(policy.requiresReloadForWithdrawal(nextConsent, true)).toBe(true);
      expect(policy.requiresReloadForWithdrawal(nextConsent, false)).toBe(false);
    }
    expect(policy.requiresReloadForWithdrawal('granted', true)).toBe(false);
    expect(policy.requiresReloadForWithdrawal('granted', false)).toBe(false);
  });
});

function source(relativePath: string): string {
  return readFileSync(new URL(relativePath, import.meta.url), 'utf8');
}

describe('tracker-free deletion wiring', () => {
  for (const directory of ['app', 'components']) {
    const entries = readdirSync(new URL(`../${directory}/`, import.meta.url), {
      recursive: true,
      encoding: 'utf8',
    });
    for (const entry of entries) {
      if (!entry.endsWith('.tsx')) continue;
      if (directory === 'components' && entry.includes('/')) continue;
      if (directory === 'app' && entry === 'account-deletion/page.tsx') continue;
      const path = `../${directory}/${entry}`;
      const contents = source(path);
      if (!contents.includes('/account-deletion/')) continue;
      test(`${directory}/${entry} uses hard navigation for deletion`, () => {
        const softLinks = contents.match(
          /<Link\b[^>]*\bhref\s*=\s*(?:["']\/account-deletion\/?["']|\{\s*["']\/account-deletion\/?["']\s*\})[^>]*>/g,
        ) ?? [];
        expect(softLinks).toEqual([]);
        expect(/<a\b[^>]*\bhref="\/account-deletion\/"/.test(contents)).toBe(true);
      });
    }
  }

  test('the component calls both document policy guards', () => {
    const component = source('../components/RedditPixel.tsx');
    expect(/requiresFreshDocument\s*\(/.test(component)).toBe(true);
    expect(/requiresReloadForWithdrawal\s*\(/.test(component)).toBe(true);
  });

  test('failed persistence reloads after publishing the denied state', () => {
    const component = source('../components/RedditPixel.tsx');
    const failure = component.match(
      /if \(!persistConsent\(nextConsent\)\) \{([\s\S]*?)\n      return;/,
    );
    expect(failure === null).toBe(false);
    expect(
      /setConsent\('denied'\)[\s\S]*postMessage\('denied'\)[\s\S]*window\.location\.reload\(\)/.test(failure![1]),
    ).toBe(true);
  });
});


describe('navigation order', () => {
  test('grant on home, visit deletion, and reload without a tracker or loop', () => {
    let trackerLoaded = redditPixelAllowed('granted', '/');
    expect(trackerLoaded).toBe(true);
    expect(policy.requiresFreshDocument('/account-deletion/', trackerLoaded)).toBe(true);

    trackerLoaded = false;
    expect(redditPixelAllowed('granted', '/account-deletion/')).toBe(false);
    expect(policy.requiresFreshDocument('/account-deletion/', trackerLoaded)).toBe(false);
  });

  test('deletion first, then home, then back and forward through deletion', () => {
    let trackerLoaded = redditPixelAllowed('granted', '/account-deletion/');
    expect(trackerLoaded).toBe(false);
    expect(policy.requiresFreshDocument('/account-deletion/', trackerLoaded)).toBe(false);

    trackerLoaded = redditPixelAllowed('granted', '/');
    expect(trackerLoaded).toBe(true);
    expect(policy.requiresFreshDocument('/', trackerLoaded)).toBe(false);
    expect(policy.requiresFreshDocument('/account-deletion/', trackerLoaded)).toBe(true);

    trackerLoaded = false;
    expect(redditPixelAllowed('granted', '/account-deletion/')).toBe(false);
    expect(policy.requiresFreshDocument('/account-deletion/', trackerLoaded)).toBe(false);

    trackerLoaded = redditPixelAllowed('granted', '/');
    expect(trackerLoaded).toBe(true);
    expect(policy.requiresFreshDocument('/account-deletion/', trackerLoaded)).toBe(true);
  });
});
