// SPDX-License-Identifier: MIT
'use client';

import { useEffect, useRef, useState } from 'react';

export default function CopyCommand({ command, label }: { command: string; label: string }) {
  const [result, setResult] = useState<'Copied' | 'Select and copy' | null>(null);
  const timer = useRef<ReturnType<typeof setTimeout> | null>(null);
  useEffect(() => () => { if (timer.current) clearTimeout(timer.current); }, []);
  async function copy() {
    try {
      if (!navigator.clipboard) { setResult('Select and copy'); return; }
      await navigator.clipboard.writeText(command);
      setResult('Copied');
      if (timer.current) clearTimeout(timer.current);
      timer.current = setTimeout(() => setResult(null), 2000);
    } catch {
      setResult('Select and copy');
    }
  }
  return <button className="copy" type="button" aria-label={result ?? label}
    aria-live="polite" data-done={result === 'Copied' ? '' : undefined} onClick={copy}>
    {result ?? 'Copy'}
  </button>;
}
