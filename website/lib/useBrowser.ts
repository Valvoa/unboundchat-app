// SPDX-License-Identifier: MIT
'use client';

import { useSyncExternalStore } from 'react';
import { detectPlatform, type PlatformId } from './platform';

// Browser-only values read through useSyncExternalStore: the static export
// renders the server snapshot, and the client takes over after hydration
// without an extra effect-driven render.

const noopSubscribe = () => () => {};

export function useHydrated(): boolean {
  return useSyncExternalStore(noopSubscribe, () => true, () => false);
}

export function usePlatform(): PlatformId | null {
  return useSyncExternalStore(
    noopSubscribe,
    () => detectPlatform(navigator),
    () => null
  );
}

const REDUCED_MOTION = '(prefers-reduced-motion: reduce)';

function subscribeReducedMotion(onChange: () => void) {
  const query = window.matchMedia(REDUCED_MOTION);
  query.addEventListener('change', onChange);
  return () => query.removeEventListener('change', onChange);
}

/** True until the client says otherwise, so server HTML never starts an animation. */
export function useReducedMotion(): boolean {
  return useSyncExternalStore(
    subscribeReducedMotion,
    () => window.matchMedia(REDUCED_MOTION).matches,
    () => true
  );
}

function subscribeScroll(onChange: () => void) {
  window.addEventListener('scroll', onChange, { passive: true });
  return () => window.removeEventListener('scroll', onChange);
}

export function useScrolledPast(offset: number): boolean {
  return useSyncExternalStore(
    subscribeScroll,
    () => window.scrollY > offset,
    () => false
  );
}
