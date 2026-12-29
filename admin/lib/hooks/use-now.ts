// SPDX-License-Identifier: MIT
'use client';

import { useState } from 'react';

// The time this view was first rendered, fixed for its lifetime so relative
// positions (countdowns, "now" markers) stay stable across re-renders.
export function useNow(): number {
  const [now] = useState(() => Date.now());
  return now;
}
