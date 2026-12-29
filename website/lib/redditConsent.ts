// SPDX-License-Identifier: MIT
export type RedditConsent = 'granted' | 'denied';

export function isAccountDeletionPath(pathname: string): boolean {
  const normalizedPath = pathname.replace(/\/+$/, '') || '/';
  return normalizedPath === '/account-deletion';
}

export function redditPixelAllowed(
  consent: RedditConsent | null | undefined,
  pathname: string = '/'
): boolean {
  return consent === 'granted' && !isAccountDeletionPath(pathname);
}

export function requiresFreshDocument(
  pathname: string,
  trackerLoadedInDocument: boolean,
): boolean {
  return isAccountDeletionPath(pathname) && trackerLoadedInDocument;
}

export function requiresReloadForWithdrawal(
  nextConsent: RedditConsent | null,
  trackerLoadedInDocument: boolean,
): boolean {
  return trackerLoadedInDocument && nextConsent !== 'granted';
}
