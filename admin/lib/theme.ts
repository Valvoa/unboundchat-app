// SPDX-License-Identifier: MIT
export const THEME_COOKIE = 'admin-theme';
export const THEME_PREFERENCES = ['system', 'light', 'dark'] as const;
export type ThemePreference = (typeof THEME_PREFERENCES)[number];

export function readThemePreference(value: string | undefined | null): ThemePreference {
  return value === 'light' || value === 'dark' ? value : 'system';
}

// Applies a preference to the live document and remembers it for a year.
export function applyThemePreference(preference: ThemePreference): void {
  const root = document.documentElement;
  if (preference === 'system') root.removeAttribute('data-theme');
  else root.setAttribute('data-theme', preference);
  document.cookie = `${THEME_COOKIE}=${preference}; Path=/; Max-Age=31536000; SameSite=Lax`;
}

// The desktop navigation rail can collapse to icons; remembered in a cookie so
// the server renders the right width on the first paint.
export const RAIL_COOKIE = 'admin-rail';

export function readRailCollapsed(value: string | undefined | null): boolean {
  return value === 'collapsed';
}

export function rememberRail(collapsed: boolean): void {
  document.cookie = `${RAIL_COOKIE}=${collapsed ? 'collapsed' : 'expanded'}; Path=/; Max-Age=31536000; SameSite=Lax`;
}
