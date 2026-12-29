// SPDX-License-Identifier: MIT
export type PlatformId = 'windows' | 'android' | 'linux' | 'ios' | 'macos';

interface NavigatorLike {
  userAgent: string;
  platform?: string;
  maxTouchPoints?: number;
}

/**
 * Best-effort guess of the visitor's platform, used only to pre-select a
 * download tab. Every platform stays one click away, so a wrong guess costs
 * nothing.
 */
export function detectPlatform(nav: NavigatorLike): PlatformId | null {
  const ua = nav.userAgent.toLowerCase();
  if (ua.includes('android')) return 'android';
  if (/iphone|ipad|ipod/.test(ua)) return 'ios';
  // iPadOS reports itself as a Mac; touch support gives it away.
  if (ua.includes('macintosh') && (nav.maxTouchPoints ?? 0) > 1) return 'ios';
  if (ua.includes('mac os x') || ua.includes('macintosh')) return 'macos';
  if (ua.includes('windows')) return 'windows';
  if (ua.includes('linux') || ua.includes('x11')) return 'linux';
  return null;
}
