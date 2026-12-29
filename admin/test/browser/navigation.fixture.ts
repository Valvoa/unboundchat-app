// SPDX-License-Identifier: MIT
/** Deterministic route adapter; production components and React remain real. */
export function usePathname() { return '/dashboard'; }
const router = { push() {}, refresh() {}, prefetch: async () => {} };
export function useRouter() { return router; }
export function useSearchParams() { return new URLSearchParams(location.search); }
