// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { renderToStaticMarkup } from 'react-dom/server';
import Footer from '../components/Footer';
import Privacy from '../components/Privacy';
import { SOURCE_CODE_URL } from '../lib/facts';

function anchor(html: string, href: string) {
  const links = html.match(/<a\b[^>]*>/g)?.filter((tag) => tag.includes(`href="${href}"`)) ?? [];
  expect(links).toHaveLength(1);
  return links[0];
}

for (const Component of [Footer, Privacy]) {
  test(`${Component.name} hides the referrer on the source code link`, () => {
    const link = anchor(renderToStaticMarkup(<Component />), SOURCE_CODE_URL);
    expect(link).toContain('rel="noreferrer"');
    expect(link).toMatch(/referrerpolicy="no-referrer"/i);
  });
}

test('internal footer links keep the default referrer behavior', () => {
  const link = anchor(renderToStaticMarkup(<Footer />), '/security/');
  expect(link).not.toMatch(/\s(?:rel|referrerpolicy)=/i);
});
