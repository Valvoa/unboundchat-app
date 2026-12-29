// SPDX-License-Identifier: MIT
'use client';

import { useCallback, useEffect, useState } from 'react';
import {
  type AdminApiError,
  fetchAdminJson,
  normalizeAdminApiError,
} from '@/lib/api/client';

export interface AdminQuery<T> {
  data: T | null;
  error: AdminApiError | null;
  loading: boolean;
  reload: () => void;
}

/** Retained data is useful while updating, but cannot certify current health. */
export function currentQueryData<T>(query: Pick<AdminQuery<T>, 'data' | 'loading' | 'error'>): T | null {
  return query.loading || query.error !== null ? null : query.data;
}

// Loads one admin endpoint and validates it with a reader. Each call site owns
// its own loading and error state, so one failing source never hides another.
// A null url means "not requested yet". Stale responses are ignored.
export function useAdminQuery<T>(
  url: string | null,
  read: (value: unknown) => T
): AdminQuery<T> {
  const [data, setData] = useState<T | null>(null);
  const [error, setError] = useState<AdminApiError | null>(null);
  const [loading, setLoading] = useState(url !== null);
  const [generation, setGeneration] = useState(0);
  const [dataUrl, setDataUrl] = useState(url);
  const [loadedKey, setLoadedKey] = useState<string | null>(null);
  const key = url === null ? null : `${url}#${generation}`;

  // Reset synchronously when the request changes, so the previous result is
  // never shown as if it answered the new filters.
  if (url !== dataUrl) {
    setDataUrl(url);
    setData(null);
  }
  if (key !== loadedKey) {
    setLoadedKey(key);
    setLoading(url !== null);
    setError(null);
  }

  useEffect(() => {
    if (url === null) return;
    let active = true;
    const controller = new AbortController();
    fetchAdminJson<unknown>(url, { cache: 'no-store', signal: controller.signal })
      .then((body) => {
        const value = read(body);
        if (active) setData(value);
      })
      .catch((nextError: unknown) => {
        if (active) setError(normalizeAdminApiError(nextError));
      })
      .finally(() => {
        if (active) setLoading(false);
      });
    return () => {
      active = false;
      controller.abort();
    };
    // `read` is a module-level function at every call site.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [url, generation]);

  const reload = useCallback(() => setGeneration((value) => value + 1), []);
  return { data, error, loading, reload };
}
