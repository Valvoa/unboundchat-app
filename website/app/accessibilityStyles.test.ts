// SPDX-License-Identifier: MIT
import { describe, expect, test } from 'bun:test';
import { readFileSync } from 'node:fs';

const globalStyles = readFileSync(
  new URL('./globals.css', import.meta.url),
  'utf8'
);

describe('global accessibility styles', () => {
  test('keeps keyboard focus visible across interactive controls', () => {
    for (const selector of [
      'a:focus-visible',
      'button:focus-visible',
      'input:focus-visible',
      'textarea:focus-visible',
      'summary:focus-visible',
      '[tabindex]:focus-visible',
    ]) {
      expect(globalStyles).toContain(selector);
    }
    expect(globalStyles).toContain('outline: 2px solid var(--accent) !important');
  });

  test('collapses animations, transitions, and smooth scrolling for reduced motion', () => {
    expect(globalStyles).toContain('@media (prefers-reduced-motion: reduce)');
    expect(globalStyles).toContain('scroll-behavior: auto !important');
    expect(globalStyles).toContain('animation-duration: 0.01ms !important');
    expect(globalStyles).toContain('animation-iteration-count: 1 !important');
    expect(globalStyles).toContain('transition-duration: 0.01ms !important');
  });
});
