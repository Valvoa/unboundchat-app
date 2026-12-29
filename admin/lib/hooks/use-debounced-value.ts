// SPDX-License-Identifier: MIT
'use client';

import { useEffect, useState } from 'react';

// Filters typed into a text box only query the server once typing pauses.
export function useDebouncedValue<T>(value: T, delayMs = 300): T {
  const [debounced, setDebounced] = useState(value);
  useEffect(() => {
    const timer = setTimeout(() => setDebounced(value), delayMs);
    return () => clearTimeout(timer);
  }, [value, delayMs]);
  return debounced;
}
