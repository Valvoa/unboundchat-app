// SPDX-License-Identifier: MIT
import { describe, expect, test } from 'bun:test';
import { detectPlatform } from './platform';

describe('detectPlatform', () => {
  const cases: [string, number, string][] = [
    ['Mozilla/5.0 (X11; Ubuntu; Linux x86_64; rv:140.0) Gecko/20100101 Firefox/140.0', 0, 'linux'],
    ['Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0 Safari/537.36', 0, 'linux'],
    ['Mozilla/5.0 (Linux; Android 15; Pixel 9) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0 Mobile Safari/537.36', 5, 'android'],
    ['Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0 Safari/537.36', 0, 'windows'],
    ['Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1', 5, 'ios'],
    ['Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15', 5, 'ios'],
    ['Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15', 0, 'macos'],
  ];
  for (const [userAgent, maxTouchPoints, expected] of cases) {
    test(`${expected} (touch points ${maxTouchPoints}): ${userAgent.slice(13, 60)}`, () => {
      expect(detectPlatform({ userAgent, maxTouchPoints })).toBe(expected);
    });
  }

  test('returns null when nothing matches', () => {
    expect(detectPlatform({ userAgent: 'curl/8.9.1' })).toBeNull();
  });
});
