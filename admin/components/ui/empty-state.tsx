// SPDX-License-Identifier: MIT
import type { ReactNode } from 'react';

// Designed emptiness: a quiet mark, what is empty, and why that may be fine.
export default function EmptyState({
  title,
  hint,
  compact = false,
  children,
}: {
  title: string;
  hint?: ReactNode;
  compact?: boolean;
  children?: ReactNode;
}) {
  return (
    <div className={`flex flex-col items-center justify-center rounded-card border border-dashed border-line-strong text-center ${compact ? 'px-4 py-6' : 'px-6 py-12'}`}>
      <svg viewBox="0 0 48 48" className={`${compact ? 'mb-2 h-7 w-7' : 'mb-3 h-10 w-10'} text-ink-3`} aria-hidden="true">
        <circle cx="24" cy="24" r="20" fill="none" stroke="currentColor" strokeWidth="1.5" strokeDasharray="3 4" />
        <path d="M16 24h16" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" />
      </svg>
      <p className="text-sm font-medium text-ink">{title}</p>
      {hint ? <p className="mt-1 max-w-sm text-xs leading-relaxed text-ink-3">{hint}</p> : null}
      {children}
    </div>
  );
}
